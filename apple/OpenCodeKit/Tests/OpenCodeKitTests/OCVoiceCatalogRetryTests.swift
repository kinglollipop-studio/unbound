import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Live voice catalog startup")
struct OCVoiceCatalogRetryTests {
    private let retry = OCVoiceCatalogRetry(timeout: .seconds(2), delays: [.zero, .zero])

    @Test func aReappearingModelStartsAfterAnEmptyList() async throws {
        let catalog = Catalog([.list(nil), .list("fixture/voice")])
        let model = try await retry.pick { try await catalog.read() }
        #expect(model == "fixture/voice")
        #expect(await catalog.reads == 2)
    }

    @Test func temporaryHTTPAndNetworkFailureRecover() async throws {
        let catalog = Catalog([.http(503), .network(.networkConnectionLost), .list("fixture/voice")])
        let model = try await retry.pick { try await catalog.read() }
        #expect(model == "fixture/voice")
        #expect(await catalog.reads == 3)
    }

    @Test func aPersistentlyEmptyListStaysUnavailable() async throws {
        let catalog = Catalog([.list(nil), .list(nil), .list(nil)])
        let model = try await retry.pick { try await catalog.read() }
        #expect(model == nil)
        #expect(await catalog.reads == 3)
    }

    @Test(arguments: [401, 403, 404, 409])
    func aPermanentErrorIsNotRetried(status: Int) async {
        let catalog = Catalog([.http(status), .list("fixture/voice")])
        do {
            _ = try await retry.pick { try await catalog.read() }
            Issue.record("A permanent refusal must not be retried.")
        } catch let error as OCError {
            #expect(error.status == status)
        } catch { Issue.record(error) }
        #expect(await catalog.reads == 1)
    }

    @Test func aHangingCatalogTimesOutAndIsCancelled() async {
        let retry = OCVoiceCatalogRetry(timeout: .milliseconds(80), delays: [.seconds(1)])
        do {
            _ = try await retry.pick {
                try await Task.sleep(for: .seconds(60))
                return "late"
            }
            Issue.record("A late catalog must not start voice.")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        } catch { Issue.record(error) }
    }

    @Test func cancellationStopsBothTheCurrentReadAndFutureRetries() async {
        let (reads, opened) = AsyncStream<Int>.makeStream()
        let retry = OCVoiceCatalogRetry(timeout: .seconds(5), delays: [.zero, .zero])
        let task = Task {
            try await retry.pick {
                opened.yield(1)
                try await Task.sleep(for: .seconds(60))
                return "late"
            }
        }
        var iterator = reads.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        opened.finish()
        let next = await iterator.next()
        #expect(next == nil)
    }

    private actor Catalog {
        enum Reply: Sendable { case list(String?), http(Int), network(URLError.Code) }
        private var replies: [Reply]
        private(set) var reads = 0

        init(_ replies: [Reply]) { self.replies = replies }

        func read() throws -> String? {
            reads += 1
            guard !replies.isEmpty else {
                Issue.record("The catalog was read too many times.")
                throw CancellationError()
            }
            switch replies.removeFirst() {
            case .list(let model): return model
            case .http(let status): throw OCError("Fixture server response.", status: status)
            case .network(let code): throw URLError(code)
            }
        }
    }
}
