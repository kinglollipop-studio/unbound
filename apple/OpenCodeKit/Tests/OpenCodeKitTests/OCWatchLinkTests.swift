import Foundation
import Testing
@testable import OpenCodeKit

@Test func watchTakesOnlyAnOpenTunnelAddress() {
    #expect(OCWatchLink.address("https://a1b2.c3d4.opentunnel.xyz\n")?.host() == "a1b2.c3d4.opentunnel.xyz")
    // A shipped build refuses loopback HTTP; only a debug simulator build allows it.
    #if targetEnvironment(simulator) && DEBUG
    #expect(OCWatchLink.address("http://127.0.0.1:4096") == URL(string: "http://127.0.0.1:4096"))
    #else
    #expect(OCWatchLink.address("http://127.0.0.1:4096") == nil)
    #expect(OCWatchLink.address("http://localhost:4096") == nil)
    #endif
    #expect(OCWatchLink.address("http://127.0.0.1:4096", allowingLocalTestServer: true) == URL(string: "http://127.0.0.1:4096"))
    #expect(OCWatchLink.address("http://127.0.0.1:4096", allowingLocalTestServer: false) == nil)
    for text in [nil, "", "http://a1b2.c3d4.opentunnel.xyz", "https://opentunnel.xyz.example.com", "https://example.com",
                 "https://user@a1b2.c3d4.opentunnel.xyz", "https://a1b2.c3d4.opentunnel.xyz/path", "https://server.tail.ts.net"] {
        #expect(OCWatchLink.address(text) == nil)
        #expect(OCWatchLink.address(text, allowingLocalTestServer: true) == nil)
    }
    #expect(OCWatchLink.address("http://example.com:4096", allowingLocalTestServer: true) == nil)
}
