import Foundation
import Testing
@testable import OpenCodeKit

@Test func screenPacketsSurviveBeingCutAnywhere() throws {
    let packets: [OCScreenWire.Packet] = [.init(kind: .host, body: Data("Studio".utf8)), .init(kind: .still),
                                          .init(kind: .picture, body: Data(repeating: 7, count: 300))]
    let sent = packets.reduce(into: Data()) { $0.append($1.data) }
    for size in [1, 4, 5, 64, sent.count] {
        var reader = OCScreenWire.Reader(), received: [OCScreenWire.Packet] = []
        for start in stride(from: 0, to: sent.count, by: size) {
            reader.append(sent[start..<min(sent.count, start + size)])
            while let packet = try reader.next() { received.append(packet) }
        }
        #expect(received == packets)
    }
}

@Test func aDamagedScreenPacketEndsTheConnection() {
    for bytes: [UInt8] in [[0, 0, 0, 0, 99], [255, 255, 255, 255, 3]] {
        var reader = OCScreenWire.Reader()
        reader.append(Data(bytes))
        #expect(throws: OCScreenWire.Damaged.self) { try reader.next() }
    }
    #expect(throws: OCScreenWire.Damaged.self) { try OCScreenWire.split(Data([0, 0, 0, 9, 1])) }
}

@Test func theDecodersPartsComeBackWhole() throws {
    let parts = [Data([1, 2, 3]), Data(), Data([4])]
    #expect(try OCScreenWire.split(OCScreenWire.join(parts)) == parts)
}

@Test func aSlowConnectionGetsFewerPicturesInsteadOfLateOnes() {
    var pace = OCScreenWire.Pace()
    for _ in 0..<7 { pace.sent(1_000, at: 0) }
    #expect(!pace.isFull)
    pace.sent(1_000, at: 0)
    #expect(pace.isFull)
    pace.received(1)
    #expect(!pace.isFull)
    // One large picture is enough to wait for.
    pace.received(7)
    pace.sent(200_000, at: 0)
    #expect(pace.isFull)
    pace.received(1)
    #expect(!pace.isFull)
    // More answers than packets change nothing.
    pace.received(5)
    pace.sent(1_000, at: 10)
    #expect(!pace.isFull && !pace.isLost(at: 24) && pace.isLost(at: 26))
}

@Test func theScreenOpensOnTheServersOwnAddress() throws {
    let hub = try #require(URL(string: "https://hub.example.ts.net:17421"))
    let key = "0123456789abcdef0123456789abcdef"
    #expect(OCServerChromeClient.stream(on: hub, token: key)?.absoluteString
        == "wss://hub.example.ts.net:17423/server-chrome/websockify?token=" + key)
    #expect(OCServerChromeClient.stream(on: hub, token: key + "&x=1") == nil)
    #expect(OCServerChromeClient.stream(on: URL(string: "http://127.0.0.1:4096")!, token: key) == nil)
}

@Test func onlyTheMacThatTheConversationUsesIsShownLive() {
    #expect(OCMacScreen(token: "", name: "Mac Studio").shows("Mac Studio"))
    #expect(OCMacScreen(token: "", name: "mac-studio").shows("Mac Studio"))
    #expect(OCMacScreen(token: "", name: nil).shows(nil))
    #expect(!OCMacScreen(token: "", name: "Mac Studio").shows(nil))
    #expect(!OCMacScreen(token: "", name: nil).shows("MacBook"))
    #expect(!OCMacScreen(token: "", name: "Mac Studio").shows("MacBook"))
}
