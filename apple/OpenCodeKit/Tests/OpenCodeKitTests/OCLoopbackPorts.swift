import Darwin
import Foundation
import Network
import Synchronization

/// The ports a test may listen on. `StockOpenCode/run.py` allows only the ones it names.
enum OCLoopbackPorts {
    private static let allowed = Mutex(ProcessInfo.processInfo.environment["OC_TEST_LOOPBACK_PORTS"]?
        .split(separator: ",").compactMap { UInt16($0) }.filter { $0 >= 1024 })

    /// Each port is given out once. Nil means that any free port will do.
    static func next() throws -> UInt16? {
        try allowed.withLock { ports in
            guard ports != nil else { return nil }
            // The ports are named before the suite starts, so another program may hold one by now.
            while let port = ports?.popLast() {
                if isFree(port) { return port }
            }
            throw POSIXError(.EADDRINUSE)
        }
    }

    /// Starts a loopback TCP listener on an allowed port and waits until it is ready.
    ///
    /// Another program can take a port after it was checked and before the listener binds it.
    /// A port that is already in use is passed over for another one.
    static func listen(
        timeout: Duration = .seconds(8),
        timeoutError: (NWEndpoint.Port) -> any Error = { _ in POSIXError(.ETIMEDOUT) },
        configure: (NWListener) -> Void
    ) async throws -> (listener: NWListener, port: NWEndpoint.Port) {
        for _ in 0..<16 {
            let wanted = try next().flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: wanted)
            let listener: NWListener
            do {
                listener = try NWListener(using: parameters)
            } catch {
                guard isAddressInUse(error) else { throw error }
                continue
            }
            configure(listener)
            let (states, feed) = AsyncStream.makeStream(of: NWListener.State.self)
            listener.stateUpdateHandler = { feed.yield($0) }
            listener.start(queue: .global())
            let deadline = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                feed.finish()
            }
            defer { deadline.cancel(); feed.finish() }
            var failure: (any Error)?
            var ready = false
            waiting: for await state in states {
                switch state {
                case .ready:
                    ready = true
                    break waiting
                case .waiting(let error), .failed(let error):
                    failure = error
                    break waiting
                default:
                    continue
                }
            }
            if ready, let port = listener.port {
                return (listener, port)
            }
            listener.cancel()
            if let failure, isAddressInUse(failure) { continue }
            throw failure ?? timeoutError(wanted)
        }
        throw POSIXError(.EADDRINUSE)
    }

    /// Free on both loopback address families, as a listener on `localhost` needs.
    static func isFree(_ port: UInt16) -> Bool {
        isFree(port, family: AF_INET) && isFree(port, family: AF_INET6)
    }

    private static func isFree(_ port: UInt16, family: Int32) -> Bool {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let bound: Int32
        if family == AF_INET6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return bound == 0
    }

    private static func isAddressInUse(_ error: any Error) -> Bool {
        if let error = error as? POSIXError { return error.code == .EADDRINUSE }
        if let error = error as? NWError, case .posix(let code) = error { return code == .EADDRINUSE }
        let nsError = error as NSError
        return nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.EADDRINUSE.rawValue)
    }
}
