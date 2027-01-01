import Foundation

/// How a Mac's screen travels to the owner's app while they watch it. Unbound's background part on the Mac and the app
/// share this file. The app first sends one line of JSON, and then one byte for every packet it receives.
enum OCScreenWire {
    enum Kind: UInt8, Sendable {
        /// Which Mac this is, so the Unbound on that Mac doesn't show it its own screen.
        case host = 1
        /// What the decoder needs before the pictures that follow.
        case format
        /// A whole picture, and what changed since the last one.
        case picture, change
        /// Nothing changed on the screen. Tells both ends that the other is still there.
        case still
        /// Why there is no picture.
        case refused
    }

    struct Packet: Equatable, Sendable {
        let kind: Kind
        var body = Data()

        var data: Data {
            var data = Data(capacity: body.count + 5)
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(kind.rawValue)
            data.append(body)
            return data
        }
    }

    struct Request: Codable, Equatable, Sendable {
        /// The picture's longer side.
        let pixels: Int

        var line: Data { ((try? JSONEncoder().encode(self)) ?? Data()) + Data([10]) }
    }

    /// The reason that the owner can do something about.
    static let needsPermission = "screen-recording"
    static let received: UInt8 = 6
    /// The Mac says `still` this often, in seconds. Either end gives up on the other after `patience`.
    static let stillEvery: TimeInterval = 5
    static let patience: TimeInterval = 15

    struct Damaged: Error {}

    #if os(macOS)
    /// The same for every program on this Mac, unlike its name, which can change with the network.
    static var thisMac: Data {
        var id = [UInt8](repeating: 0, count: 16)
        var limit = timespec(tv_sec: 1, tv_nsec: 0)
        return gethostuuid(&id, &limit) == 0 ? Data(id) : Data()
    }
    #endif

    /// Puts packets together again. The way to the app cuts them anywhere.
    struct Reader: Sendable {
        private var received = Data()
        private static let limit = 16 << 20

        mutating func append(_ data: Data) { received.append(data) }

        mutating func next() throws -> Packet? {
            guard received.count >= 5 else { return nil }
            let count = received.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard count <= Self.limit, let kind = Kind(rawValue: received[received.startIndex + 4]) else { throw Damaged() }
            guard received.count >= 5 + count else { return nil }
            let packet = Packet(kind: kind, body: Data(received.dropFirst(5).prefix(count)))
            received = Data(received.dropFirst(5 + count))
            return packet
        }
    }

    /// Several pieces of data in one body.
    static func join(_ parts: [Data]) -> Data {
        parts.reduce(into: Data()) { all, part in
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { all.append(contentsOf: $0) }
            all.append(part)
        }
    }

    static func split(_ body: Data) throws -> [Data] {
        var parts: [Data] = []
        var rest = body
        while !rest.isEmpty {
            let count = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard rest.count >= 4 + count else { throw Damaged() }
            parts.append(Data(rest.dropFirst(4).prefix(count)))
            rest = rest.dropFirst(4 + count)
        }
        return parts
    }

    /// Keeps the picture live on a slow connection. Whatever is on its way arrives late, so the Mac waits for the app to
    /// receive some of it and then sends the newest picture, instead of lining up old ones.
    struct Pace: Sendable {
        private var waiting: [(bytes: Int, at: TimeInterval)] = []
        private var bytes = 0

        var isFull: Bool { waiting.count >= 8 || bytes >= 128 << 10 }

        mutating func sent(_ count: Int, at now: TimeInterval) {
            waiting.append((count, now))
            bytes += count
        }

        mutating func received(_ packets: Int) {
            bytes -= waiting.prefix(packets).reduce(0) { $0 + $1.bytes }
            waiting.removeFirst(min(packets, waiting.count))
        }

        /// The app went away without saying so.
        func isLost(at now: TimeInterval) -> Bool { waiting.first.map { now - $0.at > patience } ?? false }
    }
}
