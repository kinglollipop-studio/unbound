#if os(macOS)
import AppKit
import AVFoundation
import Testing
@testable import OpenCodeKit

@Suite @MainActor
struct OCMacScreenPresentationTests {
    @Test func macWatchWaitsForTheH264PictureToBeDisplayReady() async throws {
        let player = OCMacScreenPlayer()
        let picture = player.beginPicture {}
        let window = offscreen(picture.layer)
        defer { player.stop(); window.close() }

        // Keep the containing surface transparent just as Watch does during opening.
        try player.receive(syntheticPicture(), from: picture)
        if !picture.layer.isReadyForDisplay {
            #expect(player.link == .opening, "Enqueueing H.264 is not proof of a displayable picture.")
        }
        try await waitForPicture(player)
        #expect(picture.layer.isReadyForDisplay)
    }

    @Test func hostHeartbeatsCannotStandInForTheFirstPicture() throws {
        let player = OCMacScreenPlayer()
        let start = ContinuousClock.now
        var closed = false
        let picture = player.beginPicture(at: start) { closed = true }
        defer { player.stop() }

        try player.receive(OCScreenWire.Packet(kind: .host, body: foreignHost()).data, from: picture, at: start)
        try player.receive(OCScreenWire.Packet(kind: .still).data, from: picture, at: start + .seconds(5))
        #expect(player.link == .opening)

        #expect(!player.check(picture, at: start + .seconds(7)))
        #expect(player.link == .lost)
        #expect(picture.layer.isHidden)
        #expect(closed)
    }

    @Test func onlyTheProvedGenerationReportsAPictureBeforeTeardown() async throws {
        let player = OCMacScreenPlayer()
        var image: CGImage?
        let first = player.beginPicture(onSnapshot: { image = $0 }) {}
        let window = offscreen(first.layer)
        defer { player.stop(); window.close() }
        #expect(image == nil)
        try player.receive(syntheticPicture(), from: first)
        try await waitForPicture(player)
        try await waitUntil { image != nil }

        let proved = try #require(image)
        try expectSyntheticPixels(proved)
        image = nil
        player.stop()
        let held = try #require(image)
        try expectSyntheticPixels(held)

        image = nil
        let replacement = player.beginPicture(onSnapshot: { image = $0 }) {}
        #expect(!player.check(first))
        try player.receive(OCScreenWire.Packet(kind: .still).data, from: replacement)
        player.stop()
        #expect(image == nil)
    }

    @Test func aProvedPictureSurvivesQuietHeartbeatsButNotSilence() async throws {
        let player = OCMacScreenPlayer()
        let start = ContinuousClock.now
        var closed = false
        let picture = player.beginPicture(at: start) { closed = true }
        let window = offscreen(picture.layer)
        defer { player.stop(); window.close() }
        try player.receive(syntheticPicture(), from: picture, at: start)
        try await waitForPicture(player)

        for seconds in [5, 11, 18, 23] {
            try player.receive(OCScreenWire.Packet(kind: .still).data, from: picture, at: start + .seconds(seconds))
            #expect(player.link == .live)
        }
        // The last heartbeat arrived at 23 seconds; keep the picture just short of eight seconds.
        #expect(player.check(picture, at: start + .milliseconds(30_999)))
        #expect(!closed)
        #expect(!player.check(picture, at: start + .seconds(31)))
        #expect(player.link == .lost)
        #expect(picture.layer.isHidden)
        #expect(closed)
        try await waitUntil { !picture.layer.isReadyForDisplay }
        #expect(!picture.layer.isReadyForDisplay)
    }

    @Test func aLateFrameCannotRestoreThePictureAfterCloseOrBleedIntoAReconnect() async throws {
        let player = OCMacScreenPlayer()
        var firstClosed = false
        let first = player.beginPicture { firstClosed = true }
        let window = offscreen(first.layer)
        defer { player.stop(); window.close() }
        let packet = try syntheticPicture()
        try player.receive(packet, from: first)
        player.stop()
        #expect(firstClosed)
        #expect(first.layer.isHidden)
        #expect(player.link == .opening)

        let second = player.beginPicture {}
        #expect(throws: CancellationError.self) { try player.receive(packet, from: first) }
        try player.receive(OCScreenWire.Packet(kind: .still).data, from: second)
        #expect(player.check(second))
        #expect(player.link == .opening)
        #expect(!second.layer.isReadyForDisplay)

        let replacement = offscreen(second.layer)
        defer { replacement.close() }
        try player.receive(packet, from: second)
        try await waitForPicture(player)
        #expect(second.layer.isReadyForDisplay)
    }

    @Test func aDamagedH264SampleCannotBecomeLive() async throws {
        let player = OCMacScreenPlayer()
        let start = ContinuousClock.now
        let picture = player.beginPicture(at: start) {}
        let window = offscreen(picture.layer)
        defer { player.stop(); window.close() }
        let format = try syntheticFormat()
        let damaged = OCScreenWire.Packet(kind: .picture, body: OCScreenWire.join([Data([0x65, 0xff])]))
        _ = try? player.receive(format.data + damaged.data, from: picture, at: start)
        try await waitUntil { player.link != .opening }

        #expect(!player.check(picture, at: start + .seconds(7)))
        #expect(player.link == .lost)
        #expect(picture.layer.isHidden)
    }

    @Test func aReconnectDoesNotStartWithAPictureDifference() throws {
        let player = OCMacScreenPlayer()
        let picture = player.beginPicture {}
        defer { player.stop() }
        let delta = OCScreenWire.Packet(kind: .change, body: OCScreenWire.join([Data([0x41, 0x9a, 0x20])]))
        try player.receive(syntheticFormat().data, from: picture)

        #expect(throws: OCScreenWire.Damaged.self) { try player.receive(delta.data, from: picture) }
        #expect(player.link == .lost)
    }

    @Test func permissionRefusalAndWatchingThisMacRemainDistinctOutcomes() throws {
        let player = OCMacScreenPlayer()
        let reason = OCScreenWire.needsPermission
        let remote = player.beginPicture {}
        defer { player.stop() }
        #expect(throws: (any Error).self) {
            try player.receive(OCScreenWire.Packet(kind: .refused, body: Data(reason.utf8)).data, from: remote)
        }
        #expect(player.link == .refused(reason))

        let local = player.beginPicture {}
        #expect(throws: (any Error).self) {
            try player.receive(OCScreenWire.Packet(kind: .host, body: OCScreenWire.thisMac).data, from: local)
        }
        #expect(player.link == .lost)
        #expect(local.layer.isHidden)
    }

    private func foreignHost() -> Data {
        let fixture = Data(repeating: 0xab, count: 16)
        return fixture == OCScreenWire.thisMac ? Data(repeating: 0xcd, count: 16) : fixture
    }

    private func syntheticFormat() throws -> OCScreenWire.Packet {
        // SPS, PPS and IDR from a synthetic 64 × 48 solid-color frame.
        let sps = try #require(Data(base64Encoded: "Z0LACtkEewEQAAADABAAAAMAKPEiZIA="))
        let pps = try #require(Data(base64Encoded: "aMuDyyA="))
        return .init(kind: .format, body: OCScreenWire.join([sps, pps]))
    }

    private func syntheticPicture() throws -> Data {
        let idr = try #require(Data(base64Encoded: "ZYiEBLxGKAAItkcAASDI4AAn0ycnJ111111114A="))
        return try syntheticFormat().data + OCScreenWire.Packet(kind: .picture, body: OCScreenWire.join([idr])).data
    }

    private func expectSyntheticPixels(_ image: CGImage) throws {
        #expect(image.width == 64)
        #expect(image.height == 48)
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixel[0] < 100 && pixel[1] > 125 && pixel[2] > 180 && pixel[3] == 255)
    }

    private func offscreen(_ layer: AVSampleBufferDisplayLayer) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        host.wantsLayer = true
        host.alphaValue = 0
        window.contentView = host
        layer.frame = host.bounds
        host.layer?.addSublayer(layer)
        window.orderFrontRegardless() // No activation, screen capture or real screen data.
        return window
    }

    private func waitForPicture(_ player: OCMacScreenPlayer) async throws {
        try await waitUntil { player.link != .opening }
        try #require(player.link == .live)
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
