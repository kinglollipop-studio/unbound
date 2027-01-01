import Foundation
import Network
import Testing
@testable import OpenCodeKit

/// A route on a port the sandbox allows, moved to another one if it was taken meanwhile.
private func makeRoute(_ lookup: @escaping OCTailnetRoute.Lookup) throws -> OCTailnetRoute? {
    for _ in 0..<8 {
        let port = try OCLoopbackPorts.next().flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        if let route = OCTailnetRoute(port: port, lookup: lookup) { return route }
    }
    return nil
}

/// Answers every request with the first line it received.
private final class EchoServer: Sendable {
    let port: NWEndpoint.Port
    private let listener: NWListener

    init() async throws {
        let running = try await OCLoopbackPorts.listen { listener in
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                    let line = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")[0]
                    // Large enough to need several reads, and the server closes right after it.
                    let body = line + String(repeating: ".", count: 300_000)
                    let reply = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                    connection.send(content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                }
            }
        }
        self.listener = running.listener
        port = running.port
    }

    deinit { listener.cancel() }
}

@Suite(.serialized) struct OCTailnetRouteTests {
    private func session(_ route: OCTailnetRoute) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        route.apply(to: configuration)
        return URLSession(configuration: configuration)
    }

    /// The name doesn't exist, so only the address from the lookup can lead to the server.
    @Test func connectsAtTheAddressTailscaleGives() async throws {
        let server = try await EchoServer()
        let route = try #require(try makeRoute { host in
            host == "box.nowhere-test.ts.net" ? .loopback : nil
        })
        defer { route.close() }
        let url = try #require(URL(string: "http://box.nowhere-test.ts.net:\(server.port.rawValue)/hello"))
        let session = session(route)
        for _ in 0..<2 {
            let (data, response) = try await session.data(from: url)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data.count > 300_000)
            #expect(String(decoding: data.prefix(19), as: UTF8.self) == "GET /hello HTTP/1.1")
        }
    }

    @Test func worksAgainAfterTheListenerIsReplaced() async throws {
        let server = try await EchoServer()
        let route = try #require(try makeRoute { _ in .loopback })
        defer { route.close() }
        let url = try #require(URL(string: "http://box.nowhere-test.ts.net:\(server.port.rawValue)/again"))
        let session = session(route)
        _ = try await session.data(from: url)
        route.reopen()
        try await Task.sleep(for: .milliseconds(500))
        let (data, _) = try await session.data(from: url)
        #expect(String(decoding: data.prefix(10), as: UTF8.self) == "GET /again")
    }

    /// Network.framework only waits when a computer refuses, which would leave the app waiting too.
    @Test func aRefusedConnectionEndsAtOnce() async throws {
        let route = try #require(try makeRoute { _ in .loopback })
        defer { route.close() }
        // Nothing listens on port 1.
        let url = try #require(URL(string: "http://box.nowhere-test.ts.net:1/"))
        let start = ContinuousClock.now
        await #expect(throws: URLError.self) { _ = try await session(route).data(from: url) }
        #expect(start.duration(to: .now) < .seconds(5))
    }

    @Test func aClosedRouteLeavesConnectionsAsTheyWere() async throws {
        let server = try await EchoServer()
        let route = try #require(try makeRoute { _ in nil })
        let session = session(route)
        route.close()
        // Any other name never goes through the route.
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)/direct"))
        let (data, _) = try await session.data(from: url)
        #expect(String(decoding: data.prefix(11), as: UTF8.self) == "GET /direct")
    }

    @Test func passesOnlyTailscaleNames() {
        func target(_ line: String) -> OCTailnetTarget? { .init(head: Data((line + "\r\nHost: x").utf8)) }
        let good = target("CONNECT Box.tail1.ts.net:17423 HTTP/1.1")
        #expect(good?.host == "box.tail1.ts.net")
        #expect(good?.port.rawValue == 17423)
        for line in [
            "CONNECT example.com:443 HTTP/1.1", "CONNECT ts.net:443 HTTP/1.1", "CONNECT evilts.net:443 HTTP/1.1",
            "CONNECT box.ts.net HTTP/1.1", "CONNECT box.ts.net:0 HTTP/1.1", "CONNECT box.ts.net:70000 HTTP/1.1",
            "CONNECT 192.168.1.1:80 HTTP/1.1", "GET http://box.ts.net:80/ HTTP/1.1", "CONNECT a/b.ts.net:443 HTTP/1.1",
            "CONNECT a..ts.net:443 HTTP/1.1", "",
        ] {
            #expect(target(line) == nil, "\(line)")
        }
    }

    @Test func asksForOneIPv4Address() throws {
        let question = try #require(OCTailnetLookup.question("a.ts.net", id: 0x1234))
        #expect([UInt8](question) == [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                                      1, 97, 2, 116, 115, 3, 110, 101, 116, 0, 0, 1, 0, 1])
        #expect(OCTailnetLookup.question("a..ts.net", id: 1) == nil)
    }

    @Test func acceptsOnlyPrivateTailscaleAddresses() {
        func reply(_ address: [UInt8], code: UInt8 = 0) -> Data {
            Data([0x12, 0x34, 0x81, 0x80 | code, 0, 1, 0, 1, 0, 0, 0, 0,
                  1, 97, 2, 116, 115, 3, 110, 101, 116, 0, 0, 1, 0, 1,
                  0xc0, 12, 0, 1, 0, 1, 0, 0, 2, 88, 0, 4] + address)
        }
        #expect(OCTailnetLookup.answer(reply([100, 64, 0, 7])) == IPv4Address("100.64.0.7"))
        #expect(OCTailnetLookup.answer(reply([208, 111, 1, 1])) == nil)
        #expect(OCTailnetLookup.answer(reply([100, 63, 1, 1])) == nil)
        #expect(OCTailnetLookup.answer(reply([100, 128, 1, 1])) == nil)
        #expect(OCTailnetLookup.answer(reply([100, 64, 0, 7], code: 3)) == nil)
        // A damaged reply is ignored at every length.
        let whole = reply([100, 64, 0, 7])
        for count in 0..<whole.count { #expect(OCTailnetLookup.answer(whole.prefix(count)) == nil) }
    }
}
