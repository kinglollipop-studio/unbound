import Darwin
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
private final class SignInReceiverFixture: OCSignInReceiver {
    private(set) var attempts: [OCOAuthAttempt] = []
    private var onReturn: (@MainActor @Sendable (String) -> Void)?
    private var onFailure: (@MainActor @Sendable () -> Void)?
    var listening: Bool { onReturn != nil }

    func start(_ attempt: OCOAuthAttempt, onReturn: @escaping @MainActor @Sendable (String) -> Void,
               onFailure: @escaping @MainActor @Sendable () -> Void) async throws {
        attempts.append(attempt)
        self.onReturn = onReturn
        self.onFailure = onFailure
    }

    func cancel() {
        onReturn = nil
        onFailure = nil
    }

    func interrupt() {
        let failure = onFailure
        cancel()
        failure?()
    }

    func receive(_ address: String) {
        let receive = onReturn
        cancel()
        receive?(address)
    }
}

@Suite(.serialized) @MainActor
struct OCBrowserReturnTests {
    @Test func supportsOnlyStockPasteEnabledHTTPLoopback() throws {
        for host in ["127.0.0.1", "[::1]", "localhost"] {
            let attempt = try makeAttempt("http://\(host):1455/auth/callback")
            #expect(OCBrowserReturn.supports(attempt))
        }
        for callback in [
            "https://127.0.0.1:1455/auth/callback", "http://0.0.0.0:1455/auth/callback",
            "http://127.0.0.2:1455/auth/callback", "http://[::ffff:127.0.0.1]:1455/auth/callback",
            "http://localhost.example:1455/auth/callback", "http://%6Cocalhost:1455/auth/callback",
            "http://name@localhost:1455/auth/callback", "http://localhost:1455/callback#fragment",
            "http://localhost/callback", "http://localhost:80/callback", "http://localhost:65536/callback",
        ] {
            #expect(!OCBrowserReturn.supports(try makeAttempt(callback)))
        }
        let callback = "http://127.0.0.1:1455/auth/callback"
        #expect(!OCBrowserReturn.supports(try makeAttempt(callback, paste: false)))
        #expect(!OCBrowserReturn.supports(try makeAttempt(callback, mode: "code")))
    }

    @Test func onlyAnExactReturnCompletesOnce() async throws {
        let port = try freePort()
        let address = "127.0.0.1:\(port)"
        let path = "/auth/callback?provider=fixture"
        let attempt = try makeAttempt("http://\(address)\(path)")
        let receiver = OCBrowserReturn()
        var returned: [String] = []
        try await receiver.start(attempt, onReturn: { returned.append($0) },
                                 onFailure: { Issue.record("Listener failed.") })
        defer { receiver.cancel() }

        let valid = path + "&state=sample&code=fixture-secret"
        let invalid = [
            request(valid, host: "localhost:\(port)"),
            request(valid, host: "127.0.0.1"),
            request(valid, host: "127.0.0.1:80"),
            request(valid, host: address, headers: "Host: \(address)\r\n"),
            request(valid, host: address, method: "POST"),
            request("/unexpected?provider=fixture&state=sample&code=fixture", host: address),
            request(valid.replacingOccurrences(of: "state=sample", with: "state=wrong"), host: address),
            request(valid.replacingOccurrences(of: "provider=fixture", with: "provider=wrong"), host: address),
            request(valid + "&state=sample", host: address),
            request(valid + "&error=denied", host: address),
            request(valid + "&code=", host: address),
            request(valid + "#fragment", host: address),
            request(valid + "&extra=%ZZ", host: address),
            request(valid + "&extra=[", host: address),
            request(valid, host: address, headers: " folded\r\n"),
            request(valid, host: address, headers: "Content-Length: 1\r\n") + "x",
            request(valid, host: address, headers: "Transfer-Encoding: chunked\r\n"),
            request(valid, host: address, headers: "Oversize: " + String(repeating: "x", count: 16_384) + "\r\n"),
            request("http://\(address)\(valid)", host: address),
        ]
        for input in invalid {
            let reply = try await exchange(input, port: port)
            #expect(reply.isEmpty)
        }
        #expect(returned.isEmpty)
        let reply = try await exchange(request(valid, host: address), port: port, split: true)
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.contains("Cache-Control: no-store\r\n"))
        #expect(!reply.contains("fixture-secret"))
        #expect(returned == ["http://\(address)\(valid)"])
        try await waitForListenerToClose(port)
    }

    @Test(arguments: [false, true])
    func localhostAcceptsBothFamilies(ipv6: Bool) async throws {
        let port = try freePort()
        let address = "localhost:\(port)"
        let attempt = try makeAttempt("http://\(address)/callback")
        let receiver = OCBrowserReturn()
        var returned: [String] = []
        try await receiver.start(attempt, onReturn: { returned.append($0) },
                                 onFailure: { Issue.record("Listener failed.") })
        defer { receiver.cancel() }

        let path = "/callback?state=sample&error=access_denied"
        let reply = try await exchange(request(path, host: address), port: port, ipv6: ipv6)
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(returned == ["http://\(address)\(path)"])
    }

    @Test func refusesAnOccupiedPortAndCleansUpOtherAddress() async throws {
        let port = try freePort()
        let competing = try socketForLoopback(port: port, ipv6: true, listening: true)
        defer { close(competing) }
        let receiver = OCBrowserReturn()
        defer { receiver.cancel() }
        let attempt = try makeAttempt("http://localhost:\(port)/callback")
        await #expect(throws: (any Error).self) {
            try await receiver.start(attempt, onReturn: { _ in Issue.record("Unexpected callback.") },
                                     onFailure: { Issue.record("Startup error should throw.") })
        }
        try await waitForListenerToClose(port)
    }

    @Test func abandoningASheetReleasesItsListenerAndCancelsOnlyTheActiveAttempt() async throws {
        let port = try freePort()
        let attempt = try makeAttempt("http://127.0.0.1:\(port)/callback")
        try await confirmation("Cancelled while Safari was presented") { cancelled in
            var handoff: OCSignInHandoff? = OCSignInHandoff()
            try await handoff?.start(attempt) { cancelled() }
            handoff?.page = attempt
            handoff = nil
        }
        try await waitForListenerToClose(port)
        let handoff = OCSignInHandoff()
        try await handoff.start(attempt) { Issue.record("A completed sign-in must not be cancelled.") }
        handoff.page = attempt
        let redirect = "/callback?state=sample&code=fixture"
        _ = try await exchange(request(redirect, host: "127.0.0.1:\(port)"), port: port)
        #expect(handoff.page == nil)
        #expect(handoff.take(for: "con_different", active: true) == nil)
        guard case .received(let address) = handoff.take(for: attempt.id, active: true) else {
            Issue.record("Missing browser response")
            return
        }
        #expect(attempt.redirectMatches(address))
        #expect(handoff.take(for: attempt.id, active: true) == nil)
        handoff.finish()
        try await waitForListenerToClose(port)
    }

    @Test func cancelledAndExpiredAttemptsReleaseTheirPort() async throws {
        let port = try freePort()
        let host = "127.0.0.1:\(port)"
        let callback = "http://\(host)/callback"
        let receiver = OCBrowserReturn()
        defer { receiver.cancel() }
        let attempt = try makeAttempt(callback)
        let starting = Task { @MainActor in
            try await receiver.start(attempt, onReturn: { _ in Issue.record("Unexpected callback.") },
                                     onFailure: { Issue.record("Cancellation should be silent.") })
        }
        starting.cancel()
        await #expect(throws: CancellationError.self) { try await starting.value }
        try await waitForListenerToClose(port)

        try await receiver.start(attempt, onReturn: { _ in Issue.record("Unexpected callback.") },
                                 onFailure: { Issue.record("Cancellation should be silent.") })
        receiver.cancel()
        try await waitForListenerToClose(port)

        let expiring = try makeAttempt(callback, expires: .now.addingTimeInterval(1))
        try await confirmation("Attempt expires") { expired in
            try await receiver.start(expiring, onReturn: { _ in Issue.record("Unexpected callback.") },
                                     onFailure: { expired() })
            try await Task.sleep(for: .milliseconds(1200))
        }
        try await waitForListenerToClose(port)
    }

    @Test func handoffResumesTheSameAttemptAfterRepeatedInterruptions() async throws {
        let attempt = try makeAttempt("http://127.0.0.1:1455/callback")
        let receiver = SignInReceiverFixture()
        let handoff = OCSignInHandoff(receiver: receiver)
        try await handoff.start(attempt) { Issue.record("A completed sign-in must not be cancelled.") }
        defer { handoff.finish() }
        handoff.page = attempt

        for _ in 0..<3 {
            receiver.interrupt()
            #expect(handoff.take(for: attempt.id, active: false) == nil)
            guard case .interrupted = handoff.take(for: attempt.id, active: true) else {
                Issue.record("The listener interruption should wait for the app to return.")
                return
            }
            try await handoff.resume(attempt)
            #expect(handoff.page == attempt)
        }

        #expect(receiver.attempts == Array(repeating: attempt, count: 4))
        let address = "http://127.0.0.1:1455/callback?state=sample&code=fixture"
        receiver.receive(address)
        guard case .received(let returned) = handoff.take(for: attempt.id, active: true) else {
            Issue.record("The rearmed listener should return the browser address.")
            return
        }
        #expect(returned == address)
        #expect(handoff.page == nil)
        #expect(handoff.take(for: attempt.id, active: true) == nil)
    }

    @Test func rearmedHandoffReleasesTheListenerAtTheOriginalDeadline() async throws {
        let attempt = try makeAttempt("http://127.0.0.1:1455/callback", expires: .now.addingTimeInterval(1))
        let receiver = SignInReceiverFixture()
        let handoff = OCSignInHandoff(receiver: receiver)
        try await handoff.start(attempt) { Issue.record("Finishing the fixture should clear the attempt.") }
        defer { handoff.finish() }
        receiver.interrupt()
        _ = handoff.take(for: attempt.id, active: true)
        try await handoff.resume(attempt)
        #expect(receiver.listening)

        try await Task.sleep(for: .milliseconds(1200))
        #expect(!receiver.listening)
        await #expect(throws: CancellationError.self) { try await handoff.resume(attempt) }
    }

    private func makeAttempt(_ callback: String, mode: String = "auto", paste: Bool = true,
                             expires: Date? = nil) throws -> OCOAuthAttempt {
        var page = URLComponents()
        page.scheme = "https"
        page.host = "provider.invalid"
        page.path = "/authorize"
        page.queryItems = [.init(name: "redirect_uri", value: callback), .init(name: "state", value: "sample")]
        var value: [String: OCValue] = [
            "attemptID": "con_fixture", "mode": .string(mode), "paste": .bool(paste),
            "url": .string(try #require(page.string)),
        ]
        if let expires {
            value["time"] = ["expires": .number(Decimal(Int(expires.timeIntervalSince1970 * 1000)))]
        }
        return try #require(OCOAuthAttempt(.object(value)))
    }

    private func request(_ path: String, host: String, method: String = "GET", headers: String = "") -> String {
        "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n\(headers)\r\n"
    }

    private func waitForListenerToClose(_ port: UInt16) async throws {
        for _ in 0..<50 {
            do {
                close(try socketForLoopback(port: port, ipv6: false, listening: false))
            } catch let error as POSIXError where error.code == .ECONNREFUSED {
                return
            } catch let error as POSIXError where error.code == .ECONNRESET {
                // The listener may close while this probe is connecting. Keep
                // checking until a fresh connection is explicitly refused.
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The loopback listener remained open.")
    }

    private func freePort() throws -> UInt16 {
        if let port = try OCLoopbackPorts.next() { return port }
        // The system hands out ports from 49152 up, so another test could get one of those before the receiver does.
        for port in (20_000..<49_152).shuffled().prefix(200) where OCLoopbackPorts.isFree(UInt16(port)) {
            return UInt16(port)
        }
        throw POSIXError(.EADDRINUSE)
    }

    private func exchange(_ input: String, port: UInt16, ipv6: Bool = false, split: Bool = false) async throws -> String {
        try await Task.detached {
            let socket = try socketForLoopback(port: port, ipv6: ipv6, listening: false)
            defer { close(socket) }
            var enabled: Int32 = 1
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let bytes = Data(input.utf8)
            func sendBytes(_ chunk: Data) {
                _ = chunk.withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
            }
            if split {
                sendBytes(bytes.prefix(20))
                usleep(20_000)
                sendBytes(bytes.dropFirst(20))
            } else {
                sendBytes(bytes)
            }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = recv(socket, &buffer, buffer.count, 0)
                guard count > 0 else { break }
                result.append(contentsOf: buffer.prefix(count))
            }
            return String(decoding: result, as: UTF8.self)
        }.value
    }
}

private func socketError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private func socketForLoopback(port: UInt16, ipv6: Bool, listening: Bool) throws -> Int32 {
    let descriptor = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw socketError() }
    func open<T>(_ address: inout T) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                let size = socklen_t(MemoryLayout<T>.size)
                return listening ? bind(descriptor, pointer, size) : connect(descriptor, pointer, size)
            }
        }
    }
    let result: Int32
    if ipv6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        result = open(&address)
    } else {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        result = open(&address)
    }
    guard result == 0, !listening || listen(descriptor, 1) == 0 else {
        let error = socketError()
        close(descriptor)
        throw error
    }
    return descriptor
}
