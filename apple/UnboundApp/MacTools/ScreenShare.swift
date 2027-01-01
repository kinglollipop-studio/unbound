import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// Sends this Mac's main screen as live video to one app that watches it, over the connection it was started with.
/// It runs only as long as that app is connected: each watcher gets a process of its own, which ends with the connection.
@MainActor
final class ScreenShare: NSObject, SCStreamOutput, SCStreamDelegate {
    private let input: Int32 = 0
    private let output: Int32 = 1
    private var received = Data()
    private var starting = false
    private var pace = OCScreenWire.Pace()
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var sources: [any DispatchSourceProtocol] = []
    /// The newest picture. It is sent once the app has received enough of the earlier ones.
    private var newest: CVPixelBuffer?
    private var waiting = false
    private var encoding = false
    /// A picture in motion is coarse. Once the screen rests, sending it again a few times makes it sharp.
    private var polish = 0
    private var newestAt: TimeInterval = 0
    private var sentAt: TimeInterval = 0
    private var format: CMFormatDescription?

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private static var asleep: Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    private static let framesPerSecond: Int32 = 30

    func run() {
        _ = signal(SIGPIPE, SIG_IGN)
        // A connection that takes nothing for this long is dead, and must not keep the recording going.
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(output, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let reading = DispatchSource.makeReadSource(fileDescriptor: input, queue: .main)
        reading.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read() } }
        reading.resume()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer.resume()
        sources = [reading, timer]
        sentAt = Self.now
        send(.host, OCScreenWire.thisMac)
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(input, &bytes, bytes.count)
        // The app closed the picture.
        guard count > 0 else { exit(0) }
        var data = Data(bytes.prefix(count))
        if !starting {
            received.append(data)
            guard received.count < 4096 else { exit(64) }
            guard let end = received.firstIndex(of: 10) else { return }
            guard let request = try? JSONDecoder().decode(OCScreenWire.Request.self, from: received[..<end]) else { exit(64) }
            data = Data(received[(end + 1)...])
            received = Data()
            start(pixels: min(3840, max(320, request.pixels)))
        }
        pace.received(data.count { $0 == OCScreenWire.received })
        offer()
    }

    private func start(pixels: Int) {
        starting = true
        guard !Self.asleep else { exit(1) }
        guard CGPreflightScreenCaptureAccess() else { return refuse(OCScreenWire.needsPermission) }
        Task {
            // The app tries again when the connection ends without a reason.
            do { try await capture(pixels: pixels) } catch { exit(1) }
        }
    }

    private func refuse(_ reason: String) {
        send(.refused, Data(reason.utf8))
        exit(0)
    }

    private func capture(pixels: Int) async throws {
        let main = CGMainDisplayID()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
            throw CocoaError(.featureUnsupported)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        let full = CGSize(width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
        let share = min(1, CGFloat(pixels) / max(full.width, full.height, 1))
        // Video needs even sides.
        let width = max(2, Int(full.width * share) / 2 * 2), height = max(2, Int(full.height * share) / 2 * 2)
        let settings = SCStreamConfiguration()
        settings.width = width
        settings.height = height
        settings.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        settings.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        settings.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        settings.showsCursor = true
        // The newest picture is kept, so the system needs a few more to go on with.
        settings.queueDepth = 6
        encoder = try Self.encoder(width: width, height: height)
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        self.stream = stream
        try await stream.startCapture()
    }

    /// Apple's settings for video calls: no picture waits for a later one.
    private static func encoder(width: Int, height: Int) throws -> VTCompressionSession {
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        // About 2.5 Mbit/s for the small window and 7 for the large view, and only while things move.
        let bitRate = min(8_000_000, max(1_500_000, width * height * 4))
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ExpectedFrameRate: framesPerSecond,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            // Nothing gets lost on the way, so one whole picture at the start is enough.
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000,
        ]
        // A setting that an encoder doesn't know leaves its default.
        for (key, value) in settings { VTSessionSetProperty(made, key: key, value: value as CFTypeRef) }
        return made
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let details = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = details.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let picture = sample.imageBuffer else { return }
        nonisolated(unsafe) let taken = picture
        // The stream was told to call on the main queue.
        MainActor.assumeIsolated {
            newest = taken
            newestAt = Self.now
            waiting = true
            polish = 4
            offer()
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) { exit(1) }

    private func tick() {
        let now = Self.now
        if pace.isLost(at: now) { exit(1) }
        if !waiting, polish > 0, now - newestAt > 0.1 {
            polish -= 1
            waiting = true
        }
        offer()
        if now - sentAt >= OCScreenWire.stillEvery {
            // A sleeping display sends no pictures, and the last one isn't live any more.
            if Self.asleep { exit(1) }
            send(.still)
        }
    }

    private func offer() {
        guard waiting, !encoding, !pace.isFull, let newest, let encoder else { return }
        waiting = false
        encoding = true
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: newest, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), duration: .invalid,
            frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            nonisolated(unsafe) let sample = sample
            DispatchQueue.main.async { MainActor.assumeIsolated { 
                // A new process gets a new encoder.
                guard status == noErr else { exit(1) }
                self?.encoded(sample)
            } }
        }
        if status != noErr { exit(1) }
    }

    /// Without a sample, the encoder left this picture out.
    private func encoded(_ sample: CMSampleBuffer?) {
        encoding = false
        if let sample, let data = try? sample.dataBuffer?.dataBytes() {
            let details = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let whole = details?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
            if whole, let format = sample.formatDescription, format != self.format {
                self.format = format
                send(.format, OCScreenWire.join(format.parameterSets.map { Data($0) }))
            }
            send(whole ? .picture : .change, data)
        }
        offer()
    }

    private func send(_ kind: OCScreenWire.Kind, _ body: Data = Data()) {
        let data = OCScreenWire.Packet(kind: kind, body: body).data
        sentAt = Self.now
        pace.sent(data.count, at: sentAt)
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = write(output, bytes.baseAddress! + done, bytes.count - done)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { exit(0) }
                done += count
            }
        }
    }
}
