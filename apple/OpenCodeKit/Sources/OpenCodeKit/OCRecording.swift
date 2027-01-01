import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// OpenCode gives a model the text, images and PDFs in a message, but not its
/// audio. A recording therefore travels with a transcript that any model reads.
struct OCRecordingTranscriber: Sendable {
    let client: OCTranscriptionClient

    /// Returns an empty transcript when nobody speaks in the recording.
    @concurrent func transcript(of file: OCComposeFile, directory: String) async throws -> String {
        let copy = FileManager.default.temporaryDirectory
            .appending(component: UUID().uuidString)
            .appendingPathExtension((file.name as NSString).pathExtension)
        defer { try? FileManager.default.removeItem(at: copy) }
        #if os(iOS)
        try file.data.write(to: copy, options: .completeFileProtection)
        #else
        try file.data.write(to: copy)
        #endif

        let recording = try OCRecordingReader(copy)
        let model = try await client.resolveModel(directory: directory)
        var passages: [String] = []
        while let clip = try recording.next() {
            do {
                passages.append(try await client.transcribe(wav: OCVoiceWAV.file(clip), directory: directory,
                                                            language: "auto", model: model))
            } catch OCTranscriptionError.noSpeech {
                continue
            }
        }
        return passages.joined(separator: " ")
    }
}

/// Reads any audio file the system can open as short 16 kHz mono clips, so an
/// hour of speech never has to fit in memory or in one request.
final class OCRecordingReader {
    static let unreadable = OCError("This recording couldn’t be read. Try sending it as an M4A, MP3 or WAV file.")
    private static let bytesPerSecond = 16_000 * MemoryLayout<Int16>.size
    /// The length dictation already sends in one request.
    static let clipBytes = 60 * bytesPerSecond
    /// A longer remainder is worth a clip of its own.
    private static let longestBytes = clipBytes + bytesPerSecond
    private static let searchBytes = 15 * bytesPerSecond
    private static let frameBytes = bytesPerSecond / 10

    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private var pcm = Data()
    private var ended = false

    init(_ url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else { throw Self.unreadable }
        converter.downmix = true
        self.file = file
        self.converter = converter
        self.input = input
        self.output = output
    }

    /// The next clip of 16-bit PCM, or nil after the last one.
    func next() throws -> Data? {
        while !ended, pcm.count <= Self.longestBytes { try fill() }
        guard !pcm.isEmpty else { return nil }
        let clip = pcm.count > Self.longestBytes ? Data(pcm.prefix(Self.quietCut(in: pcm))) : pcm
        pcm = Data(pcm.dropFirst(clip.count))
        return clip
    }

    private func fill() throws {
        var failure: NSError?
        var unreadable = false
        let status = converter.convert(to: output, error: &failure) { [file, input] _, status in
            guard file.framePosition < file.length else {
                status.pointee = .endOfStream
                return nil
            }
            do { try file.read(into: input) } catch { unreadable = true }
            guard !unreadable, input.frameLength > 0 else {
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return input
        }
        guard status != .error, !unreadable else { throw Self.unreadable }
        if output.frameLength > 0, let samples = output.int16ChannelData?.pointee {
            pcm.append(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
        }
        ended = status == .endOfStream
    }

    /// Cuts where the last seconds of a full clip are quietest, which is
    /// rarely in the middle of a word.
    static func quietCut(in pcm: Data) -> Int {
        let starts = stride(from: clipBytes - searchBytes, to: clipBytes, by: frameBytes)
        return pcm.withUnsafeBytes { bytes in
            func level(_ start: Int) -> Int {
                stride(from: start, to: start + frameBytes, by: 2).reduce(0) {
                    $0 + Int(bytes.loadUnaligned(fromByteOffset: $1, as: Int16.self).magnitude)
                }
            }
            let quietest = starts.map { (start: $0, level: level($0)) }.min { $0.level < $1.level }
            return (quietest?.start ?? clipBytes - frameBytes) + frameBytes / 2
        }
    }
}

extension OCComposeFile {
    var isRecording: Bool {
        mime.hasPrefix("audio/")
            || UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .audio) == true
    }

    /// The file itself and, for a recording, the words in it.
    func inputs() throws -> [OCPromptFile] {
        let file = try OCPromptFile(data: data, name: name, mimeType: mime)
        guard let transcript, !transcript.isEmpty else { return [file] }
        let text = "Transcript of the attached recording “\(name)”:\n\n\(transcript)\n"
        return [file, try OCPromptFile(data: Data(text.utf8), name: name + " transcript.txt", mimeType: "text/plain")]
    }
}
