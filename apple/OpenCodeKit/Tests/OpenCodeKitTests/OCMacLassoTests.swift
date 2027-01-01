#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCMacLassoTests {
    @Test func removingAnOlderCopyDoesNotRemoveTheVisiblePrompt() {
        let lasso = OCMacLasso()
        let optimistic = UUID(), confirmed = UUID()
        let actual = CGRect(x: 60, y: 30, width: 100, height: 42)
        lasso.rememberSource(optimistic) { actual.offsetBy(dx: -30, dy: 0) }
        lasso.rememberSource(confirmed) { actual }
        lasso.forgetSource(optimistic)
        #expect(lasso.source?() == actual)
        lasso.forgetSource(confirmed)
        #expect(lasso.source == nil)
    }

    @Test func anEndpointBehindListChromeIsNotVisible() {
        let f = Rows()
        f.board.rememberViewport { CGRect(x: 200, y: 95, width: 250, height: 130) }
        #expect(f.board.visibleFrame(of: "review") == nil)
        var stopped = false
        #expect(!f.board.watchRows(["review": f.original]) { stopped = true })
        #expect(f.target.report == nil)
        #expect(!stopped)
        #expect(f.board.visibleFrame(of: "unrelated") != nil)
    }

    @Test func anotherInputCannotInheritTheStroke() throws {
        let idle = try OCMessage(raw: ["id": "idle", "type": "idle"])
        let prompt = try OCMessage(raw: ["id": "owner", "type": "user", "metadata": ["unbound.owner": true]])
        let reply = try OCMessage(raw: ["id": "reply", "type": "assistant"])
        let later = try OCMessage(raw: ["id": "later", "type": "user", "metadata": ["unbound.owner": true]])
        let automatic = try OCMessage(raw: ["id": "auto", "type": "synthetic", "metadata": ["source": "subagent"]])
        #expect(OCMacLasso.ownerTurn(in: [idle, prompt, reply], prompt: "owner", after: "idle")?.map(\.id) == ["reply"])
        #expect(OCMacLasso.ownerTurn(in: [idle, prompt, reply, later], prompt: "owner", after: "idle") == nil)
        #expect(OCMacLasso.ownerTurn(in: [idle, prompt, automatic], prompt: "owner", after: "idle") == nil)
        #expect(OCMacLasso.ownerTurn(in: [idle, automatic, prompt, reply], prompt: "owner", after: "idle") == nil)
        #expect(OCMacLasso.ownerTurn(in: [prompt, reply], prompt: "owner", after: "idle") == nil)
    }

    @Test func movingAnEndpointCancelsOnlyItsLiveStroke() throws {
        let f = Rows()
        var stops = 0
        try #require(f.board.watchRows(["review": f.original]) { stops += 1 })
        #expect(f.other.report == nil)
        f.target.report?(f.original)
        #expect(stops == 0)
        let previousReport = f.target.report
        f.target.report?(f.original.offsetBy(dx: 0, dy: 48))
        #expect(stops == 1)
        #expect(f.target.report == nil)
        previousReport?(f.original.offsetBy(dx: 0, dy: 96))
        #expect(stops == 1)
    }

    @Test(arguments: [false, true]) func theWatchedRowCannotDisappearOrBeReplaced(replacing: Bool) throws {
        let f = Rows()
        var stops = 0
        try #require(f.board.watchRows(["review": f.original]) { stops += 1 })
        f.board.forgetRow("unrelated", owner: f.otherID)
        f.board.forgetRow("review", owner: UUID())
        #expect(stops == 0)
        if replacing {
            f.board.rememberRow("review", owner: UUID(), frame: { f.original }, setMonitor: { _ in })
        } else {
            f.board.forgetRow("review", owner: f.targetID)
        }
        #expect(stops == 1)
        #expect(f.target.report == nil)
    }

    @Test func windowResizeReleasesTheStrokeDuringTheResize() throws {
        _ = NSApplication.shared
        let surface = OCMacLasso.Surface(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: 40, y: 140))
        stem.addLine(to: CGPoint(x: 210, y: 160))
        var stops = 0
        surface.play(stem: stem, fork: CGPoint(x: 210, y: 160), ends: [CGPoint(x: 260, y: 175)]) {
            stops += 1
        }
        surface.resizeSubviews(withOldSize: CGSize(width: 350, height: 300))
        #expect(stops == 1)
    }

    @Test(arguments: [false, true]) func theStrokeMatchesChatNotTheNativeWindow(dark: Bool) throws {
        _ = NSApplication.shared
        let lasso = OCMacLasso()
        let palette = DuetPalette.resolved(for: dark ? .dark : .light, theme: .unbound)
        let host = NSHostingView(rootView: OCMacLassoOverlay(lasso: lasso).environment(\.duetPalette, palette))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        let surface = try #require(lasso.surface)
        let native: NSAppearance.Name = dark ? .aqua : .darkAqua
        surface.appearance = NSAppearance(named: native)
        try #require(surface.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == native)
        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: 40, y: 140))
        stem.addLine(to: CGPoint(x: 210, y: 160))
        surface.play(stem: stem, fork: CGPoint(x: 210, y: 160), ends: [CGPoint(x: 260, y: 175)]) {}
        defer { surface.removeStroke() }

        let layers = try #require(surface.layer?.sublayers?.last?.sublayers)
        let colors = layers.compactMap { ($0 as? CAShapeLayer)?.strokeColor }
        let approved = dark ? [255, 149, 109, 255] : [183, 67, 33, 255]
        #expect(colors.count == 3)
        for color in colors {
            #expect(color.components?.map { Int(($0 * 255).rounded()) } == approved)
        }
        withExtendedLifetime(host) {}
    }

    private final class Row {
        var report: ((CGRect) -> Void)?
    }

    @MainActor private struct Rows {
        let board = OCRowFrames()
        let target = Row()
        let other = Row()
        let targetID = UUID()
        let otherID = UUID()
        let original = CGRect(x: 240, y: 80, width: 160, height: 44)

        init() {
            let page = CGRect(x: 200, y: 0, width: 250, height: 250)
            board.rememberPage { page }
            board.rememberViewport { page }
            let original = original, target = target, other = other
            board.rememberRow("review", owner: targetID, frame: { original }, setMonitor: { target.report = $0 })
            board.rememberRow("unrelated", owner: otherID, frame: { original.offsetBy(dx: 0, dy: 100) },
                              setMonitor: { other.report = $0 })
        }
    }
}
#endif
