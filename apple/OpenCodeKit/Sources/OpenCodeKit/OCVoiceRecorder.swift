#if os(iOS) || os(macOS)
import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class OCVoiceRecorder {
    /// A bound on memory for a recording that was left running.
    nonisolated static let maximumDuration: TimeInterval = 30 * 60

    struct Recording: Equatable, Sendable {
        /// 16 kHz mono 16-bit PCM.
        let pcm: Data
        /// Why capture ended before the owner stopped it.
        var issue: Issue?
    }

    enum Issue: LocalizedError, Equatable {
        case inUse, permission, unavailable, interrupted, limit, empty

        var errorDescription: String? {
            switch self {
            case .inUse: "Finish dictating in the other draft first."
            case .permission: "Allow microphone access for Unbound in Settings to use dictation."
            case .unavailable: "Unbound couldn’t capture microphone audio. Try again."
            case .interrupted: "Dictation stopped because the microphone was interrupted."
            case .limit: "Dictation stopped at its 30-minute limit."
            case .empty: "No audio was recorded. Start dictation and speak before stopping."
            }
        }
    }

    private typealias Completion = @MainActor (Result<Recording, Error>) -> Void

    private final class Take {
        enum Phase { case starting, recording, finishing }

        let id: UUID
        let capture: MicrophoneCapture
        let completion: Completion
        var artifactAudio: OCArtifactPlayback.Hold?
        var phase = Phase.starting
        var startupIssue: Issue?
        var deadline: Task<Void, Never>?
        var finishing: Task<Void, Never>?
        var reachedLimit = false

        init(id: UUID, capture: MicrophoneCapture, completion: @escaping Completion) {
            self.id = id
            self.capture = capture
            self.completion = completion
        }
    }

    private static weak var active: OCVoiceRecorder?
    private var take: Take?

    isolated deinit { cancel() }

    /// Also writes the audio to `kept` as it arrives.
    func start(keeping kept: OCKeptRecording? = nil,
               onCompletion: @escaping @MainActor (Result<Recording, Error>) -> Void) async throws {
        // The previous draft may have just asked to stop. It still owns its audio
        // until capture is torn down, even though the next draft's model is ready.
        await Self.active?.take?.finishing?.value
        try Task.checkCancellation()
        guard Self.active == nil else { throw Issue.inUse }

        let id = UUID()
        let capture = MicrophoneCapture(file: kept?.writer()) { [weak self] issue in
            self?.captureFailed(issue, for: id)
        }
        let take = Take(id: id, capture: capture, completion: onCompletion)
        Self.active = self
        self.take = take

        do {
            let granted = await microphoneIsAuthorized()
            try verifyStart(take)
            guard granted else { throw Issue.permission }

            OCFileAudioPlayback.yieldToMicrophone()
            let hold = OCArtifactPlayback.shared.holdForVoice()
            take.artifactAudio = hold
            await hold.ready()
            try verifyStart(take)
            try await capture.start()
            try verifyStart(take)
            take.phase = .recording
            take.deadline = Task { [weak self, weak take] in
                do {
                    try await Task.sleep(for: .seconds(Self.maximumDuration))
                } catch { return }
                guard let self, let take, self.take === take else { return }
                take.reachedLimit = true
                stop()
            }
        } catch {
            if self.take === take { cancel() }
            throw error
        }
    }

    func stop() {
        guard let take, take.phase == .recording else { return }
        take.phase = .finishing
        take.deadline?.cancel()
        #if os(iOS)
        // Outside the app, only the microphone kept it running.
        let time = OCBackgroundTime("Finish recording")
        #endif
        take.finishing = Task { [weak self] in
            #if os(iOS)
            defer { time.end() }
            #endif
            let result = await take.capture.finish()
            take.artifactAudio?.release()
            take.artifactAudio = nil
            take.finishing = nil
            guard let self, self.take === take else { return }
            release()
            take.completion(result.map { recording in
                Recording(pcm: recording.pcm, issue: recording.issue ?? (take.reachedLimit ? .limit : nil))
            }.mapError { $0 as Error })
        }
    }

    /// The PCM captured so far, after the first `offset` bytes.
    func capturedAudio(from offset: Int) async -> Data {
        guard let take, take.phase == .recording else { return Data() }
        return await take.capture.snapshot(from: offset)
    }

    func cancel() {
        guard let take else { return }
        release()
        take.deadline?.cancel()
        take.capture.cancel()
        if let hold = take.artifactAudio {
            take.artifactAudio = nil
            Task {
                await MicrophoneCapture.waitForTeardown()
                hold.release()
            }
        }
    }

    /// Frees the microphone for a voice call. A recording ends but keeps what was said.
    static func stopForVoice() async {
        OCFileAudioPlayback.yieldToMicrophone()
        repeat {
            if active?.take?.phase == .starting { active?.cancel() } else { active?.stop() }
            await MicrophoneCapture.waitForTeardown()
        } while active != nil
    }

    private func release() {
        take = nil
        if Self.active === self { Self.active = nil }
    }

    private func verifyStart(_ take: Take) throws {
        try Task.checkCancellation()
        guard self.take === take else { throw CancellationError() }
        if let issue = take.startupIssue { throw issue }
    }

    private func microphoneIsAuthorized() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    private func captureFailed(_ issue: Issue, for id: UUID) {
        guard let take, take.id == id else { return }
        switch take.phase {
        case .starting: take.startupIssue = issue
        case .recording: stop()
        case .finishing: break
        }
    }
}

#if os(iOS)
/// Asks iOS for time to finish something after the owner has left the app.
@MainActor
public final class OCBackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    public init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    public func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif

/// Session state belongs to sessionQueue. Audio samples and capture errors belong to sampleQueue.
private final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private typealias Issue = OCVoiceRecorder.Issue

    private static let sessionQueue = DispatchQueue(label: "Unbound.dictation.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "Unbound.dictation.samples", qos: .userInitiated)
    private let reportFailure: @MainActor @Sendable (OCVoiceRecorder.Issue) -> Void

    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var observations: [NSObjectProtocol] = []
    #if os(iOS)
    private var restoreAudioSession: (() -> Void)?
    #endif

    private var audio = OCVoiceWAV()
    private var failure: Issue?
    private let file: OCKeptRecording.Writer?

    init(file: OCKeptRecording.Writer?, reportFailure: @escaping @MainActor @Sendable (OCVoiceRecorder.Issue) -> Void) {
        self.file = file
        self.reportFailure = reportFailure
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.sessionQueue.async {
                do {
                    try self.startSession()
                    continuation.resume()
                } catch {
                    self.stopSession()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func finish() async -> Result<OCVoiceRecorder.Recording, OCVoiceRecorder.Issue> {
        await withCheckedContinuation { continuation in
            Self.sessionQueue.async {
                self.stopSession()
                self.sampleQueue.async {
                    // An interruption ends the recording but keeps what was said.
                    let pcm = self.audio.pcm
                    self.audio = OCVoiceWAV()
                    self.file?.close()
                    continuation.resume(returning: pcm.isEmpty ? .failure(self.failure ?? .empty)
                                        : .success(.init(pcm: pcm, issue: self.failure)))
                }
            }
        }
    }

    func snapshot(from offset: Int) async -> Data {
        await withCheckedContinuation { continuation in
            sampleQueue.async { continuation.resume(returning: Data(self.audio.pcm.dropFirst(offset))) }
        }
    }

    func cancel() {
        Self.sessionQueue.async {
            self.stopSession()
            self.sampleQueue.async {
                self.audio = OCVoiceWAV()
                self.file?.close()
            }
        }
    }

    static func waitForTeardown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async { continuation.resume() }
        }
    }

    private func startSession() throws {
        guard let device = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device) else { throw Issue.unavailable }

        let session = AVCaptureSession()
        #if os(iOS)
        // Capture uses the app's audio session, so the audio background mode keeps it running outside
        // the app. AVFoundation sets it up for recording and leaves restoring it to us. A voice call
        // waits for that in `waitForTeardown`.
        let shared = AVAudioSession.sharedInstance()
        let category = shared.category, mode = shared.mode, options = shared.categoryOptions
        restoreAudioSession = {
            try? shared.setActive(false, options: .notifyOthersOnDeactivation)
            try? shared.setCategory(category, mode: mode, options: options)
        }
        #endif
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { throw Issue.unavailable }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw Issue.unavailable }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        self.output = output
        self.session = session

        let center = NotificationCenter.default
        let sessionEvents: [(Notification.Name, Issue)] = [
            (AVCaptureSession.wasInterruptedNotification, .interrupted),
            (AVCaptureSession.didStopRunningNotification, .interrupted),
            (AVCaptureSession.runtimeErrorNotification, .unavailable)
        ]
        observations = sessionEvents.map { name, issue in
            center.addObserver(forName: name, object: session, queue: nil) { [weak self] _ in
                self?.enqueueFailure(issue)
            }
        }
        observations.append(center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil
        ) { [weak self] _ in
            self?.enqueueFailure(.interrupted)
        })

        session.startRunning()
        guard session.isRunning else { throw Issue.unavailable }
        #if os(iOS)
        guard !session.isInterrupted else { throw Issue.interrupted }
        #endif
    }

    private func stopSession() {
        observations.forEach(NotificationCenter.default.removeObserver)
        observations.removeAll()
        session?.stopRunning()
        output?.setSampleBufferDelegate(nil, queue: nil)
        output = nil
        session = nil
        #if os(iOS)
        restoreAudioSession?()
        restoreAudioSession = nil
        #endif
    }

    private func enqueueFailure(_ issue: Issue) {
        sampleQueue.async { self.recordFailure(issue) }
    }

    private func recordFailure(_ issue: Issue) {
        guard failure == nil else { return }
        failure = issue
        Task { @MainActor [reportFailure] in reportFailure(issue) }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard failure == nil, !audio.isFull else { return }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let format = AVAudioFormat(formatDescription: description),
              let copyFrameCount = Int32(exactly: frameCount),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(copyFrameCount)) else {
            recordFailure(.unavailable)
            return
        }

        input.frameLength = AVAudioFrameCount(copyFrameCount)
        let recorded = audio.pcm.count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: copyFrameCount, into: input.mutableAudioBufferList
        ) == noErr, audio.append(input) else {
            recordFailure(.unavailable)
            return
        }
        file?.append(audio.pcm.subdata(in: recorded..<audio.pcm.count))
    }
}

struct OCVoiceWAV {
    private static let sampleRate = 16_000
    private static let bytesPerFrame = MemoryLayout<Int16>.size
    static let maximumPCMBytes = sampleRate * bytesPerFrame * Int(OCVoiceRecorder.maximumDuration)

    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: true
    )
    private var converter: AVAudioConverter?
    private(set) var pcm = Data()

    var isFull: Bool { pcm.count == Self.maximumPCMBytes }

    mutating func append(_ input: AVAudioPCMBuffer) -> Bool {
        guard !isFull, input.frameLength > 0 else { return true }
        guard let outputFormat else { return false }
        if input.format == outputFormat { return appendPCM(input) }

        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            converter?.primeMethod = .none
            converter?.downmix = true
        }
        let estimatedFrames = ceil(Double(input.frameLength) * outputFormat.sampleRate / input.format.sampleRate)
        guard let frameCapacity = AVAudioFrameCount(exactly: estimatedFrames + 64),
              let converter,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCapacity) else { return false }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        return status != .error && appendPCM(output)
    }

    private mutating func appendPCM(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard buffer.frameLength > 0 else { return true }
        guard let samples = buffer.int16ChannelData?.pointee else { return false }
        let byteCount = min(Int(buffer.frameLength) * Self.bytesPerFrame, Self.maximumPCMBytes - pcm.count)
        pcm.append(contentsOf: UnsafeRawBufferPointer(start: samples, count: byteCount))
        return true
    }

    static func file(_ pcm: Data) -> Data {
        var file = Data("RIFF".utf8)

        func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) }
        }

        appendLittleEndian(UInt32(36 + pcm.count))
        file.append(contentsOf: "WAVEfmt ".utf8)
        appendLittleEndian(UInt32(16)) // PCM format chunk size
        appendLittleEndian(UInt16(1)) // PCM
        appendLittleEndian(UInt16(1)) // Mono
        appendLittleEndian(UInt32(sampleRate))
        appendLittleEndian(UInt32(sampleRate * bytesPerFrame))
        appendLittleEndian(UInt16(bytesPerFrame))
        appendLittleEndian(UInt16(bytesPerFrame * 8))
        file.append(contentsOf: "data".utf8)
        appendLittleEndian(UInt32(pcm.count))
        file.append(pcm)
        return file
    }
}
#endif
