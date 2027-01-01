import Foundation
import Testing
@testable import OpenCodeKit

@Test func watchTakesOnlyAnOpenTunnelAddress() {
    #expect(OCWatchLink.address("https://a1b2.c3d4.opentunnel.xyz\n")?.host() == "a1b2.c3d4.opentunnel.xyz")
    for text in [nil, "", "http://a1b2.c3d4.opentunnel.xyz", "https://opentunnel.xyz.example.com", "https://example.com",
                 "https://user@a1b2.c3d4.opentunnel.xyz", "https://a1b2.c3d4.opentunnel.xyz/path", "https://server.tail.ts.net"] {
        #expect(OCWatchLink.address(text) == nil)
    }
}
