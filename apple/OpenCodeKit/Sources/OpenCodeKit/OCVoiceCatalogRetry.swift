import Foundation

/// OpenCode can briefly return an empty catalog during a reload. Retry only discovery, never the paid session request.
struct OCVoiceCatalogRetry: Sendable {
    var timeout: Duration = .seconds(15)
    var delays: [Duration] = [.seconds(1), .seconds(2), .seconds(3), .seconds(3), .seconds(3)]

    func pick(_ read: @escaping @Sendable () async throws -> String?) async throws -> String? {
        let deadline = ContinuousClock.now + timeout
        var delays = delays.makeIterator()
        while true {
            try Task.checkCancellation()
            var failure: (any Error)?
            do {
                let attemptDeadline = min(deadline, ContinuousClock.now + .seconds(4))
                if let model = try await readModel(read, until: attemptDeadline) { return model }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                guard Self.isTemporary(error) else { throw error }
                failure = error
            }
            guard let delay = delays.next(), ContinuousClock.now + delay < deadline else {
                if let failure { throw failure }
                return nil
            }
            try await Task.sleep(for: delay)
        }
    }

    private func readModel(_ read: @escaping @Sendable () async throws -> String?,
                           until deadline: ContinuousClock.Instant) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await read()
            }
            group.addTask {
                try await Task.sleep(until: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            let model = try await group.next() ?? nil
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            return model
        }
    }

    static func isTemporary(_ error: any Error) -> Bool {
        if let status = (error as? OCError)?.status {
            return [408, 429, 500, 502, 503, 504].contains(status)
        }
        switch (error as? URLError)?.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable: return true
        default: return false
        }
    }
}
