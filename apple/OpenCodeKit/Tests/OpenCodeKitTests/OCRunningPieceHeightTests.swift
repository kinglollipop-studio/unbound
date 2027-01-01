#if os(macOS)
import AppKit
import JavaScriptCore
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCRunningPieceHeightTests {
    /// Shows the piece in a reply and gives back every height it had, and how many of them came late.
    private func heights(of html: String, turning: Bool = false) async throws -> (all: [CGFloat], late: Int) {
        let key = "test-" + UUID().uuidString
        OCRunningPieces.shared.run(key)
        defer { OCRunningPieces.shared.stop(key) }
        let host = NSHostingView(rootView: ScrollView {
            OCDrawingPanel(drawing: OCDrawing(source: html, runs: true), key: key)
        })
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 390, height: 1_000), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        var all: [CGFloat] = [], late = 0
        func watch(_ seconds: Double, _ seen: () -> Void) async throws {
            let end = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < end {
                host.layoutSubtreeIfNeeded()
                if let now = OCPictureShapes.known("piece." + key), now != all.last { all.append(now); seen() }
                try await Task.sleep(for: .milliseconds(4))
            }
        }
        // The page needs a moment to start on a busy Mac.
        let started = ContinuousClock.now + .seconds(20)
        while all.isEmpty, ContinuousClock.now < started { try await watch(0.1) {} }
        try await watch(2) {}
        if turning {
            let before = all
            window.setContentSize(CGSize(width: 700, height: 1_000))
            // An offscreen page can report its new width late on a busy Mac. Wait for the report
            // itself, then watch the settled height.
            let deadline = ContinuousClock.now + .seconds(10)
            while all == before, ContinuousClock.now < deadline { try await watch(0.1) {} }
        }
        try await watch(1) { late += 1 }
        return (all, late)
    }

    @Test func aPieceThatIsTallerWhenItsPanelIsLowSettlesOnTheTallerHeight() async throws {
        let seen = try await heights(of: "<style>main{height:180px}@media(max-height:250px){main{height:360px}}</style><main>Tip</main>")
        #expect(seen.late == 0, "It still changes: \(seen.all.suffix(6))")
        #expect(seen.all.last == 360)
        #expect(seen.all.count < 12)
    }

    @Test func aPieceWhoseScriptAnswersEveryNewHeightSettlesToo() async throws {
        let seen = try await heights(of: """
            <main style="height:180px">Tip</main>
            <script>addEventListener('resize', () => { document.querySelector('main').style.height = innerHeight < 250 ? '360px' : '180px' })</script>
            """)
        #expect(seen.late == 0, "It still changes: \(seen.all.suffix(6))")
        #expect(seen.all.last == 360)
        #expect(seen.all.count < 12)
    }

    @Test func aPieceThatMeasuresItselfByItsPanelStillFindsItsHeight() async throws {
        let seen = try await heights(of: "<style>.c{height:50vh}</style><div class=c>Tip</div><p>More</p>")
        #expect(seen.late == 0)
        #expect(try #require(seen.all.last) < 110)
    }

    /// Runs the page's height script by itself, with the clock and the page's size in hand, and gives back the heights
    /// it reported. A window off the screen stops drawing at times that a test can't choose.
    private func reported(_ steps: [(at: Int, height: Int)]) throws -> [Int] {
        let script = try #require(JSContext())
        script.evaluateScript("""
            var clock = \(steps[0].at), tall = \(steps[0].height), heights = [], measure;
            var innerWidth = 390, innerHeight = 0;
            var performance = { now: () => clock };
            var document = { documentElement: { getBoundingClientRect: () => ({ height: tall }) } };
            var webkit = { messageHandlers: { unboundHeight: { postMessage: height => heights.push(height) } } };
            function MutationObserver() { this.observe = () => {} }
            function ResizeObserver(send) { this.observe = () => { measure = send } }
            function addEventListener() {}
            """)
        script.evaluateScript(OCArtifactPage.heightScript)
        for step in steps.dropFirst() { script.evaluateScript("clock = \(step.at); tall = \(step.height); measure()") }
        #expect(script.exception == nil)
        return try #require(script.evaluateScript("heights").toArray() as? [Int])
    }

    /// Opening and closing a part a few times in a row looks like a page that never settles.
    @Test func aPieceStillGetsLowerAfterItsHeightWentBackAndForthQuickly() throws {
        let quick = (0..<6).map { (at: $0 * 100, height: $0 % 2 == 0 ? 300 : 180) }
        #expect(try reported(quick + [(at: 10_000, height: 160)]).last == 160)
        // One that never rests still stays on the taller height.
        let restless = (0..<60).map { (at: $0 * 100, height: $0 % 2 == 0 ? 300 : 180) }
        #expect(try reported(restless).suffix(20).allSatisfy { $0 == 300 })
    }

    @Test func aPieceGetsLowerWhenTheScreenTurnsWide() async throws {
        let seen = try await heights(of: "<style>main{height:300px}@media(min-width:500px){main{height:160px}}</style><main>Tip</main>", turning: true)
        #expect(seen.all == [300, 160])
    }
}
#endif