import Foundation
import Network

/// Receives one stock OpenCode browser redirect on the device running the app.
@MainActor
final class OCBrowserReturn {
    private enum Failure: Error {
        case unsupported
        case unavailable
        case expired
    }

    private struct Endpoint {
        let host: String
        let port: NWEndpoint.Port
        let addresses: [NWEndpoint.Host]

        init?(_ attempt: OCOAuthAttempt) {
            guard attempt.allowsRedirect, let callback = attempt.callback,
                  callback.scheme == "http", callback.user == nil, callback.password == nil,
                  callback.fragment == nil, let host = callback.encodedHost,
                  let value = callback.port, value >= 1024,
                  let rawPort = UInt16(exactly: value), let port = NWEndpoint.Port(rawValue: rawPort),
                  !callback.percentEncodedPath.hasPrefix("//"),
                  callback.string?.hasPrefix("http://\(host):\(value)/") == true else { return nil }
            switch host {
            case "127.0.0.1": addresses = [.ipv4(.loopback)]
            case "[::1]": addresses = [.ipv6(.loopback)]
            case "localhost": addresses = [.ipv4(.loopback), .ipv6(.loopback)]
            default: return nil
            }
            self.host = host
            self.port = port
        }

        var authority: String { "\(host):\(port.rawValue)" }

        func listener(_ address: NWEndpoint.Host) throws -> NWListener {
            let parameters = NWParameters.tcp
            // An explicit numeric loopback bind confines the socket to this device.
            // Interface filters on the listener also reject Safari's local return on iOS.
            parameters.requiredLocalEndpoint = .hostPort(host: address, port: port)
            // Network.framework needs address reuse to bind both loopback families to one port.
            parameters.allowLocalEndpointReuse = addresses.count == 2
            return try NWListener(using: parameters)
        }
    }

    private struct Client {
        let connection: NWConnection
        let timer: Task<Void, Never>
        var bytes = Data()
    }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let headerLimit = 16_384
    private var generation: UUID?
    private var listeners: [NWListener] = []
    private var ready: Set<Int> = []
    private var startup: CheckedContinuation<Void, any Error>?
    private var timer: Task<Void, Never>?
    private var deadline = Date.distantPast
    private var clients: [UUID: Client] = [:]
    private var onReturn: (@MainActor @Sendable (String) -> Void)?
    private var onFailure: (@MainActor @Sendable () -> Void)?

    static func supports(_ attempt: OCOAuthAttempt) -> Bool { Endpoint(attempt) != nil }

    init() {}

    isolated deinit { cancel() }

    func start(_ attempt: OCOAuthAttempt, onReturn: @escaping @MainActor @Sendable (String) -> Void,
               onFailure: @escaping @MainActor @Sendable () -> Void) async throws {
        try Task.checkCancellation()
        guard let endpoint = Endpoint(attempt) else { throw Failure.unsupported }
        let now = Date()
        let deadline = min(attempt.expires ?? .distantFuture, now.addingTimeInterval(300))
        guard deadline > now else { throw Failure.expired }
        cancel()
        let generation = UUID()
        listeners = try endpoint.addresses.map { try endpoint.listener($0) }
        self.generation = generation
        self.deadline = deadline
        self.onReturn = onReturn
        self.onFailure = onFailure

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startup = continuation
                timer = timeout(min(deadline.timeIntervalSince(now), 3), generation: generation)
                for (index, listener) in listeners.enumerated() {
                    listener.stateUpdateHandler = { [weak self] state in
                        MainActor.assumeIsolated { self?.changed(state, index: index, generation: generation) }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == generation, self.startup == nil,
                                  Date() < self.deadline, self.clients.count < 8 else {
                                connection.cancel()
                                return
                            }
                            self.accept(connection, for: attempt, at: endpoint)
                        }
                    }
                    listener.start(queue: .main)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.generation == generation { self?.cancel() }
            }
        }
        guard !Task.isCancelled, self.generation == generation else {
            if self.generation == generation { cancel() }
            throw CancellationError()
        }
    }

    func cancel() {
        stop(startupError: CancellationError())
    }

    private func changed(_ state: NWListener.State, index: Int, generation: UUID) {
        guard self.generation == generation else { return }
        switch state {
        case .ready:
            ready.insert(index)
            guard ready.count == listeners.count, let startup else { return }
            guard Date() < deadline else { fail(.expired); return }
            self.startup = nil
            timer?.cancel()
            timer = timeout(deadline.timeIntervalSinceNow, generation: generation)
            startup.resume()
        case .waiting, .failed, .cancelled:
            fail(.unavailable)
        case .setup:
            break
        @unknown default:
            fail(.unavailable)
        }
    }

    private func timeout(_ interval: TimeInterval, generation: UUID) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, interval))) } catch { return }
            guard let self, self.generation == generation else { return }
            self.fail(Date() < self.deadline ? .unavailable : .expired)
        }
    }

    private func fail(_ reason: Failure) {
        let failure = startup == nil ? onFailure : nil
        stop(startupError: reason)
        failure?()
    }

    private func stop(startupError: any Error) {
        generation = nil
        timer?.cancel()
        timer = nil
        for listener in listeners { listener.cancel() }
        listeners.removeAll()
        ready.removeAll()
        for client in clients.values {
            client.timer.cancel()
            client.connection.cancel()
        }
        clients.removeAll()
        onReturn = nil
        onFailure = nil
        let startup = self.startup
        self.startup = nil
        startup?.resume(throwing: startupError)
    }

    private func accept(_ connection: NWConnection, for attempt: OCOAuthAttempt, at endpoint: Endpoint) {
        switch connection.endpoint {
        case .hostPort(.ipv4(let ip), _) where ip.rawValue == IPv4Address.loopback.rawValue: break
        case .hostPort(.ipv6(let ip), _) where ip.rawValue == IPv6Address.loopback.rawValue: break
        default: connection.cancel(); return
        }
        let id = UUID()
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.dropClient(id)
        }
        clients[id] = Client(connection: connection, timer: timer)
        connection.start(queue: .main)
        receive(id, for: attempt, at: endpoint)
    }

    private func receive(_ id: UUID, for attempt: OCOAuthAttempt, at endpoint: Endpoint) {
        guard let client = clients[id] else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headerLimit - client.bytes.count) {
            [weak self] bytes, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, self.clients[id] != nil else { return }
                guard error == nil else { self.dropClient(id); return }
                if let bytes { self.clients[id]?.bytes.append(bytes) }
                guard let request = self.clients[id]?.bytes else { return }
                if request.range(of: Self.headerEnd) != nil {
                    if Date() < self.deadline, let redirect = Self.redirect(request, for: attempt, at: endpoint) {
                        self.returnToApp(redirect, from: id)
                    } else {
                        self.dropClient(id)
                    }
                } else if complete || request.count >= Self.headerLimit {
                    self.dropClient(id)
                } else {
                    self.receive(id, for: attempt, at: endpoint)
                }
            }
        }
    }

    private func dropClient(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.timer.cancel()
        client.connection.cancel()
    }

    private func returnToApp(_ redirect: String, from id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.timer.cancel()
        let handler = onReturn
        stop(startupError: CancellationError())
        let connection = client.connection
        connection.send(content: Self.response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        handler?(redirect)
    }

    private static func redirect(_ request: Data, for attempt: OCOAuthAttempt, at endpoint: Endpoint) -> String? {
        guard request.count <= headerLimit, let end = request.range(of: headerEnd),
              end.upperBound == request.endIndex,
              let headers = String(data: request.prefix(upTo: end.lowerBound), encoding: .ascii) else { return nil }
        let lines = headers.components(separatedBy: "\r\n")
        let method = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard method.count == 3, method[0] == "GET", method[2] == "HTTP/1.1" else { return nil }
        let target = String(method[1])
        guard target.hasPrefix("/"), !target.hasPrefix("//"),
              !target.contains("#"), !target.contains("\\"),
              target.utf8.allSatisfy({ (33...126).contains($0) }), target.removingPercentEncoding != nil else { return nil }

        var host: String?
        var length: String?
        for line in lines.dropFirst() {
            let header = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard header.count == 2, !header[0].isEmpty,
                  header[0].utf8.allSatisfy({ tokenBytes.contains($0) }),
                  header[1].utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
            switch header[0].lowercased() {
            case "host":
                guard host == nil else { return nil }
                host = header[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            case "content-length":
                guard length == nil else { return nil }
                length = header[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            case "transfer-encoding": return nil
            default: break
            }
        }
        let redirect = "http://\(endpoint.authority)\(target)"
        guard host == endpoint.authority, length == nil || length == "0",
              URL(string: redirect, encodingInvalidCharacters: false) != nil,
              attempt.redirectMatches(redirect) else { return nil }
        return redirect
    }

    private static let tokenBytes = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)

    private static let response: Data = {
        let body = "Sign-in response received. You can return to Unbound."
        return Data("""
        HTTP/1.1 200 OK\r
        Content-Type: text/plain; charset=utf-8\r
        Content-Length: \(body.utf8.count)\r
        Cache-Control: no-store\r
        Content-Security-Policy: default-src 'none'; frame-ancestors 'none'\r
        Referrer-Policy: no-referrer\r
        X-Content-Type-Options: nosniff\r
        Connection: close\r
        \r
        \(body)
        """.utf8)
    }()
}
