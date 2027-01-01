import Foundation
import Network
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

/// Connects to a Tailscale computer at its private address.
///
/// iCloud Private Relay looks names up on the public internet. When a computer's
/// `ts.net` name has a public record too, the device ends up at Tailscale's
/// public servers instead of the computer. `URLSession` can't be given an
/// address for a name, but it can be given a proxy. This one runs inside the
/// app, asks Tailscale itself where the computer is, and passes the encrypted
/// bytes along. The certificate is still checked against the name, so a wrong
/// address can never receive a token.
final class OCTailnetRoute: Sendable {
    static let domain = "ts.net"

    #if os(iOS)
    static let shared: OCTailnetRoute? = OCTailnetRoute()
    #else
    static let shared: OCTailnetRoute? = nil
    #endif

    typealias Lookup = @Sendable (_ host: String) async -> IPv4Address?

    let port: NWEndpoint.Port
    private let lookup: Lookup
    private let queue: DispatchQueue
    private let listener: Mutex<NWListener>
    private let known = Mutex<[String: IPv4Address]>([:])

    /// Nil when this device can't listen for itself. Connections then go by name.
    init?(port wanted: NWEndpoint.Port = .any, lookup: @escaping Lookup = { await OCTailnetLookup.address(of: $0) }) {
        let queue = DispatchQueue(label: OCBuildProfile.current.queueLabel("tailnet"))
        guard let first = try? Self.makeListener(port: wanted) else { return nil }
        let settled = DispatchSemaphore(value: 0)
        first.stateUpdateHandler = { state in
            switch state {
            case .ready, .waiting, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        // Connections that arrive before `self` exists are refused.
        first.newConnectionHandler = { $0.cancel() }
        first.start(queue: queue)
        guard settled.wait(timeout: .now() + 1) == .success, first.state == .ready,
              let port = first.port else {
            first.cancel()
            return nil
        }
        self.port = port
        self.lookup = lookup
        self.queue = queue
        listener = Mutex(first)
        queue.sync { serve(first) }
        #if os(iOS)
        // iOS may close a waiting socket while the app is suspended, without saying so.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.reopen() }
        #endif
    }

    /// Other names, and everything if this route stops working, connect as usual.
    func apply(to configuration: URLSessionConfiguration) {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: port))
        proxy.matchDomains = [Self.domain]
        proxy.allowFailover = true
        configuration.proxyConfigurations = [proxy]
    }

    /// Listen again on the same port, so sessions that already use it carry on.
    func reopen(attempts: Int = 10) {
        queue.async { [weak self] in
            guard let self, let next = try? Self.makeListener(port: port) else { return }
            let previous = listener.withLock { current in
                defer { current = next }
                return current
            }
            previous.stateUpdateHandler = nil
            previous.cancel()
            serve(next, attempts: attempts)
            next.start(queue: queue)
        }
    }

    func close() {
        listener.withLock {
            $0.stateUpdateHandler = nil
            $0.cancel()
        }
    }

    private static func makeListener(port: NWEndpoint.Port) throws -> NWListener {
        let parameters = NWParameters.tcp
        // Only this device can reach the listener.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = true
        return try NWListener(using: parameters)
    }

    private func serve(_ listener: NWListener, attempts: Int = 10) {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard case .failed = state, attempts > 0 else { return }
            self?.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.reopen(attempts: attempts - 1) }
        }
    }

    // MARK: One connection

    private func accept(_ client: NWConnection) {
        client.start(queue: queue)
        let limit = Task {
            try await Task.sleep(for: .seconds(5))
            client.cancel()
        }
        readRequest(client, Data()) { [weak self] target, rest in
            limit.cancel()
            guard let self, let target else {
                Self.send(Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8), to: client, last: true) { _ in client.cancel() }
                return
            }
            Task { self.connect(client, to: target, at: await self.address(of: target.host), sending: rest) }
        }
    }

    private func readRequest(_ client: NWConnection, _ read: Data,
                             then: @escaping @Sendable (OCTailnetTarget?, Data) -> Void) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            let bytes = read + (data ?? Data())
            if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                then(OCTailnetTarget(head: bytes[..<end.lowerBound]), Data(bytes[end.upperBound...]))
            } else if done || error != nil || bytes.count > 16_384 {
                client.cancel()
            } else {
                self?.readRequest(client, bytes, then: then)
            }
        }
    }

    /// Tailscale's answer, else the last one it gave.
    private func address(of host: String) async -> IPv4Address? {
        if let found = await lookup(host) {
            known.withLock { $0[host] = found }
            return found
        }
        return known.withLock { $0[host] }
    }

    private func connect(_ client: NWConnection, to target: OCTailnetTarget, at address: IPv4Address?, sending rest: Data) {
        let host: NWEndpoint.Host = address.map { .ipv4($0) } ?? .init(target.host)
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let server = NWConnection(to: .hostPort(host: host, port: target.port), using: parameters)
        let limit = Task {
            try await Task.sleep(for: .seconds(30))
            server.cancel()
            client.cancel()
        }
        server.stateUpdateHandler = { state in
            switch state {
            case .ready:
                limit.cancel()
                Self.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), to: client) { failed in
                    guard !failed else { return server.cancel() }
                    Self.pass(from: server, to: client)
                    Self.send(rest, to: server) { failed in
                        failed ? client.cancel() : Self.pass(from: client, to: server)
                    }
                }
            // A refused connection only waits. The app should hear about it now.
            case .waiting, .failed:
                limit.cancel()
                server.cancel()
                client.cancel()
            default: break
            }
        }
        client.stateUpdateHandler = { state in
            if case .failed = state { server.cancel() }
        }
        server.start(queue: queue)
    }

    /// Reads the next bytes only after the last ones were taken, so a slow reader holds back a fast sender.
    private static func pass(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
            guard error == nil else {
                source.cancel()
                destination.cancel()
                return
            }
            send(data ?? Data(), to: destination, last: done) { failed in
                // Either side closing ends the whole connection. Cancelling still delivers what was sent.
                if failed || done {
                    source.cancel()
                    destination.cancel()
                } else {
                    pass(from: source, to: destination)
                }
            }
        }
    }

    private static func send(_ data: Data, to connection: NWConnection, last: Bool = false,
                             then: @escaping @Sendable (_ failed: Bool) -> Void) {
        guard !data.isEmpty else {
            guard last else { return then(false) }
            return connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                   completion: .contentProcessed { then($0 != nil) })
        }
        connection.send(content: data, completion: .contentProcessed { error in
            // The end goes out by itself. Sent together with the last bytes, it can lose them.
            guard last, error == nil else { return then(error != nil) }
            send(Data(), to: connection, last: true, then: then)
        })
    }
}

/// The computer and port in a `CONNECT` request. Only Tailscale names are allowed.
struct OCTailnetTarget: Equatable, Sendable {
    let host: String
    let port: NWEndpoint.Port

    init?(head: Data) {
        guard let line = String(data: head, encoding: .utf8)?.components(separatedBy: "\r\n").first else { return nil }
        let words = line.split(separator: " ")
        guard words.count == 3, words[0] == "CONNECT", words[2].hasPrefix("HTTP/1.") else { return nil }
        let parts = words[1].split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let number = UInt16(parts[1]), number > 0,
              let port = NWEndpoint.Port(rawValue: number) else { return nil }
        let host = parts[0].lowercased()
        guard host.hasSuffix("." + OCTailnetRoute.domain), OCTailnetLookup.labels(host) != nil else { return nil }
        self.host = host
        self.port = port
    }
}

/// Asks the resolver that Tailscale runs on this device, which knows only private addresses for the tailnet's names.
enum OCTailnetLookup {
    static func address(of host: String, server: NWEndpoint = .hostPort(host: "100.100.100.100", port: 53),
                        within limit: Duration = .seconds(2)) async -> IPv4Address? {
        let id = UInt16.random(in: .min ... .max)
        guard let question = question(host, id: id) else { return nil }
        let parameters = NWParameters.udp
        parameters.preferNoProxies = true
        let connection = NWConnection(to: server, using: parameters)
        defer { connection.cancel() }
        let (answers, feed) = AsyncStream.makeStream(of: IPv4Address?.self)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: receive(connection, id: id, feed)
            case .failed, .cancelled: feed.finish()
            default: break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        let clock = Task {
            // A lost packet gets one more try.
            for wait in [limit / 4, limit * 3 / 4] {
                connection.send(content: question, completion: .idempotent)
                try await Task.sleep(for: wait)
            }
            feed.finish()
        }
        defer { clock.cancel() }
        for await answer in answers { return answer }
        return nil
    }

    private static func receive(_ connection: NWConnection, id: UInt16, _ feed: AsyncStream<IPv4Address?>.Continuation) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil else { return feed.finish() }
            if let data, data.count >= 12, data.prefix(2).elementsEqual([UInt8(id >> 8), UInt8(id & 0xff)]) {
                feed.yield(answer(data))
            } else {
                receive(connection, id: id, feed)
            }
        }
    }

    static func labels(_ host: String) -> [Substring]? {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.allSatisfy({ label in
            1...63 ~= label.utf8.count && label.utf8.allSatisfy {
                48...57 ~= $0 || 65...90 ~= $0 || 97...122 ~= $0 || $0 == 45 || $0 == 95
            }
        }) else { return nil }
        return labels
    }

    static func question(_ host: String, id: UInt16) -> Data? {
        guard let labels = labels(host) else { return nil }
        // One question, recursion allowed, for an IPv4 address.
        var data = Data([UInt8(id >> 8), UInt8(id & 0xff), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in labels {
            data.append(UInt8(label.utf8.count))
            data.append(contentsOf: label.utf8)
        }
        data.append(contentsOf: [0, 0, 1, 0, 1])
        return data
    }

    /// The first private Tailscale address (100.64.0.0/10) in a reply.
    static func answer(_ reply: Data) -> IPv4Address? {
        let bytes = [UInt8](reply)
        guard bytes.count >= 12, bytes[2] & 0x80 != 0, bytes[3] & 0x0f == 0 else { return nil }
        func number(_ at: Int) -> Int? {
            at + 1 < bytes.count ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : nil
        }
        func afterName(_ start: Int) -> Int? {
            var at = start
            while at < bytes.count {
                if bytes[at] == 0 { return at + 1 }
                if bytes[at] & 0xc0 == 0xc0 { return at + 2 }
                at += Int(bytes[at]) + 1
            }
            return nil
        }
        guard let questions = number(4), let answers = number(6) else { return nil }
        var at = 12
        for _ in 0..<questions {
            guard let next = afterName(at) else { return nil }
            at = next + 4
        }
        for _ in 0..<answers {
            guard let next = afterName(at), let type = number(next), let length = number(next + 8),
                  next + 10 + length <= bytes.count else { return nil }
            let value = bytes[(next + 10)..<(next + 10 + length)]
            if type == 1, length == 4, value.first == 100, 64...127 ~= value[value.startIndex + 1] {
                return IPv4Address(Data(value))
            }
            at = next + 10 + length
        }
        return nil
    }
}
