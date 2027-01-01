import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Connects to the running tools helper's screen socket, requests real frames, decodes them and prints proof of one
/// fresh non-black picture. A still display is accepted with `changed` false; no picture or only a black picture reports
/// `screen not checked` so a sleeping display does not roll back an update.
enum ScreenCheck {
    private struct Failure: Error { let message: String }
    private struct PermissionMissing: Error {}
    private struct Proof: Encodable {
        let width: Int
        let height: Int
        let bytes: Int
        let nonzero: Int
        let frames: Int
        let changed_pixels: Int
        let changed: Bool
        let checksum: String
    }
    private struct NotChecked: Encodable {
        let screen: String
        let reason: String
    }
    private enum Outcome {
        case proof(Proof)
        case notChecked(NotChecked)
    }
    private struct Frame {
        let width: Int
        let height: Int
        let bytes: Int
        let nonzero: Int
        let checksum: String
        let pixels: [UInt8]
    }
    private final class FrameResult: @unchecked Sendable {
        private let lock = NSLock()
        private var status: OSStatus = noErr
        private var image: CVPixelBuffer?

        func set(_ status: OSStatus, _ image: CVPixelBuffer?) {
            lock.lock()
            self.status = status
            self.image = image
            lock.unlock()
        }

        func read() -> (OSStatus, CVPixelBuffer?) {
            lock.lock()
            defer { lock.unlock() }
            return (status, image)
        }
    }
    private final class Decoder {
        private let session: VTDecompressionSession

        init(format: CMVideoFormatDescription) throws {
            var made: VTDecompressionSession?
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
            let created = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                decompressionSessionOut: &made)
            guard created == noErr, let made else {
                throw Failure(message: "could not create the picture decoder (\(created))")
            }
            session = made
        }

        deinit { VTDecompressionSessionInvalidate(session) }

        func decode(_ sample: CMSampleBuffer) throws -> CVPixelBuffer {
            let result = FrameResult()
            let finished = DispatchSemaphore(value: 0)
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                result.set(status, image)
                finished.signal()
            }
            guard status == noErr else { throw Failure(message: "could not decode the picture (\(status))") }
            guard finished.wait(timeout: .now() + 5) == .success else {
                throw Failure(message: "the picture decoder timed out")
            }
            let (frameStatus, image) = result.read()
            guard frameStatus == noErr, let image else {
                throw Failure(message: "the picture decoder returned no frame (\(frameStatus))")
            }
            return image
        }
    }

    private struct Configuration {
        let socket: String
        let timeout: Double
        let pixels: Int
    }

    static func run(arguments: [String]) -> Int32 {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        do {
            let outcome = try check(try configuration(arguments))
            let data: Data
            switch outcome {
            case .proof(let proof): data = try JSONEncoder().encode(proof)
            case .notChecked(let result): data = try JSONEncoder().encode(result)
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([10]))
            return 0
        } catch is PermissionMissing {
            FileHandle.standardError.write(Data("screen-check: the helper has no Screen Recording permission\n".utf8))
            return 2
        } catch let error as Failure {
            FileHandle.standardError.write(Data("screen-check: \(error.message)\n".utf8))
            return 1
        } catch {
            FileHandle.standardError.write(Data("screen-check: \(error)\n".utf8))
            return 1
        }
    }

    private static func configuration(_ arguments: [String]) throws -> Configuration {
        var socket = folder.appending(path: "screen.sock").path(percentEncoded: false)
        var timeout = 12.0
        var pixels = 640
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--socket":
                index += 1
                guard index < arguments.count else { throw Failure(message: "--socket needs a path") }
                socket = arguments[index]
            case "--timeout":
                index += 1
                guard index < arguments.count, let value = Double(arguments[index]), value > 0 else {
                    throw Failure(message: "--timeout needs a positive number")
                }
                timeout = value
            case "--pixels":
                index += 1
                guard index < arguments.count, let value = Int(arguments[index]), value > 0 else {
                    throw Failure(message: "--pixels needs a positive number")
                }
                pixels = value
            default:
                throw Failure(message: "unknown argument \(arguments[index])")
            }
            index += 1
        }
        return Configuration(socket: socket, timeout: timeout, pixels: pixels)
    }

    private static func check(_ configuration: Configuration) throws -> Outcome {
        let fd = try connect(configuration.socket, timeout: configuration.timeout)
        defer { close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + configuration.timeout
        guard write(fd, OCScreenWire.Request(pixels: configuration.pixels).line) else {
            throw Failure(message: "could not ask the screen gateway for a picture")
        }
        var reader = OCScreenWire.Reader()
        var format: CMVideoFormatDescription?
        var decoder: Decoder?
        var canDecode = false
        var proofFrame: Frame?
        var observationDeadline: TimeInterval?
        var frames = 0
        var sawBlack = false
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let limit = min(deadline, observationDeadline ?? deadline)
            let remaining = limit - now
            guard remaining > 0 else {
                return finished(proofFrame, frames: frames, sawBlack: sawBlack)
            }
            setTimeout(fd, remaining)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return finished(proofFrame, frames: frames, sawBlack: sawBlack)
                }
                if proofFrame != nil { return finished(proofFrame, frames: frames, sawBlack: sawBlack) }
                throw Failure(message: "could not read the screen gateway: \(String(cString: strerror(errno)))")
            }
            guard count > 0 else {
                return finished(proofFrame, frames: frames, sawBlack: sawBlack,
                                noPictureReason: "the screen gateway closed before a picture arrived")
            }
            reader.append(Data(bytes.prefix(count)))
            var packets = 0
            while let packet = try reader.next() {
                packets += 1
                switch packet.kind {
                case .host, .still:
                    break
                case .refused:
                    let reason = String(decoding: packet.body, as: UTF8.self)
                    if reason == OCScreenWire.needsPermission { throw PermissionMissing() }
                    return .notChecked(NotChecked(screen: "screen not checked",
                                                  reason: "the helper refused the screen: \(reason)"))
                case .format:
                    do {
                        format = try CMVideoFormatDescription(h264ParameterSets: OCScreenWire.split(packet.body),
                                                              nalUnitHeaderLength: 4)
                    } catch {
                        throw Failure(message: "the screen format was damaged")
                    }
                    guard let format else { throw Failure(message: "the screen format was damaged") }
                    decoder = try Decoder(format: format)
                    canDecode = false
                case .picture, .change:
                    guard let format, let decoder else {
                        throw Failure(message: "a picture arrived before its format")
                    }
                    guard packet.kind == .picture || canDecode else {
                        throw Failure(message: "a changed picture arrived before a whole picture")
                    }
                    guard !packet.body.isEmpty else { throw Failure(message: "the screen gateway sent an empty picture") }
                    let sample = try sampleBuffer(packet.body, format: format)
                    let image = try decoder.decode(sample)
                    if packet.kind == .picture { canDecode = true }
                    let current = try snapshot(image)
                    frames += 1
                    if current.nonzero == 0 {
                        sawBlack = true
                        continue
                    }
                    if let proofFrame {
                        let changed = changedPixels(proofFrame, current)
                        if changed > 0 {
                            return .proof(Proof(width: current.width, height: current.height, bytes: current.bytes,
                                                nonzero: current.nonzero, frames: frames, changed_pixels: changed,
                                                changed: true, checksum: current.checksum))
                        }
                        return .proof(Proof(width: current.width, height: current.height, bytes: current.bytes,
                                            nonzero: current.nonzero, frames: frames, changed_pixels: 0,
                                            changed: false, checksum: current.checksum))
                    }
                    proofFrame = current
                    // Give a moving screen a moment to show a second picture; a still screen is still accepted.
                    observationDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 1.0)
                }
            }
            if packets > 0, !write(fd, Data(repeating: OCScreenWire.received, count: packets)) {
                if proofFrame != nil || sawBlack {
                    return finished(proofFrame, frames: frames, sawBlack: sawBlack)
                }
                throw Failure(message: "the screen gateway stopped reading")
            }
        }
    }

    private static func finished(_ frame: Frame?, frames: Int, sawBlack: Bool,
                                 noPictureReason: String = "timed out waiting for a picture from the screen gateway") -> Outcome {
        if let frame {
            return .proof(Proof(width: frame.width, height: frame.height, bytes: frame.bytes,
                                nonzero: frame.nonzero, frames: max(1, frames), changed_pixels: 0,
                                changed: false, checksum: frame.checksum))
        }
        let reason = sawBlack ? "only a black picture arrived; the display may be asleep" : noPictureReason
        return .notChecked(NotChecked(screen: "screen not checked", reason: reason))
    }

    private static func setTimeout(_ fd: Int32, _ seconds: Double) {
        let whole = max(0, Int(seconds))
        let fraction = max(0, min(999_999, Int((seconds - Double(whole)) * 1_000_000)))
        var limit = timeval(tv_sec: whole, tv_usec: Int32(fraction))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func connect(_ path: String, timeout: Double) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else { throw Failure(message: "the screen socket path is too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(message: "could not make a socket") }
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw Failure(message: "could not connect to \(path): \(reason)")
        }
        return fd
    }

    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if count == 0 { return false }
                sent += count
            }
            return true
        }
    }

    private static func sampleBuffer(_ body: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        let length = body.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw Failure(message: "could not allocate a picture buffer") }
        status = body.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                 offsetIntoDestination: 0, dataLength: length)
        }
        guard status == noErr else { throw Failure(message: "could not copy the picture") }
        let timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var timingValue = timing
        var size = length
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timingValue,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw Failure(message: "could not build the picture sample") }
        return sample
    }

    private static func snapshot(_ image: CVPixelBuffer) throws -> Frame {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let row = CVPixelBufferGetBytesPerRow(image)
        let pixelRow = width * 4
        guard width >= 32, height >= 32, row >= pixelRow, let base = CVPixelBufferGetBaseAddress(image) else {
            throw Failure(message: "the decoded picture is too small (\(width)x\(height))")
        }
        var pixels = [UInt8](repeating: 0, count: pixelRow * height)
        var nonzero = 0
        var checksum: UInt64 = 14_695_981_039_346_656_037
        let raw = UnsafeRawPointer(base)
        pixels.withUnsafeMutableBufferPointer { buffer in
            for y in 0..<height {
                let source = raw.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
                let offset = y * pixelRow
                for x in 0..<pixelRow {
                    let byte = source[x]
                    buffer[offset + x] = byte
                    // Alpha is always opaque in decoded BGRA, so black is zero color, not zero bytes.
                    if byte != 0, x % 4 != 3 { nonzero += 1 }
                    checksum = (checksum ^ UInt64(byte)) &* 1_099_511_628_211
                }
            }
        }
        return Frame(width: width, height: height, bytes: pixels.count, nonzero: nonzero,
                     checksum: String(format: "%016llx", checksum), pixels: pixels)
    }

    private static func changedPixels(_ before: Frame, _ after: Frame) -> Int {
        guard before.width == after.width, before.height == after.height else {
            return max(before.width * before.height, after.width * after.height)
        }
        var changed = 0
        before.pixels.withUnsafeBufferPointer { old in
            after.pixels.withUnsafeBufferPointer { new in
                for index in stride(from: 0, to: new.count, by: 4) {
                    if old[index] != new[index] || old[index + 1] != new[index + 1]
                        || old[index + 2] != new[index + 2] {
                        changed += 1
                    }
                }
            }
        }
        return changed
    }
}
