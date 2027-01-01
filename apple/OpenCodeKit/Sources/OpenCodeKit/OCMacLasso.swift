#if os(macOS)
import AppKit
import QuartzCore
import SwiftUI

extension EnvironmentValues {
    @Entry var ocMacLasso: OCMacLasso?
}

/// Draws a temporary thread between a fresh owner prompt and its first visible task launches.
@MainActor final class OCMacLasso {
    private(set) var chat: String?
    private var pane = false
    private var drawn = false
    private var monitor: Any?
    private var collection: Task<Void, Never>?
    private var children: [String] = []
    private(set) var prompt: String?
    private var oldChildren = Set<String>()
    private var latestBoundary: String?
    private var sawPrompt = false
    private var sawRunning = false
    private(set) var awaitsLaunchReceipts = false
    private var sourceOwner: UUID?
    private(set) var source: (() -> CGRect)?
    var transcriptArea: (() -> CGRect)?
    var overlayArea: (() -> CGRect)?
    weak var board: OCRowFrames?
    weak var surface: Surface?
    private weak var watchedBoard: OCRowFrames?

    func scope(chat: String?, pane: Bool) {
        if self.chat != chat {
            stop()
            drawn = false
            self.chat = chat
        }
        if self.pane && !pane { stop() }
        self.pane = pane
    }

    func sent(_ id: String, in thread: OCThread) {
        stop()
        guard chat == thread.id, pane, !drawn, thread.loaded, thread.connected, thread.active.isEmpty,
              !thread.waitingForUser, !thread.hasPendingDelivery, thread.inbox.isEmpty else { return }
        let boundary = thread.rows.last { !$0.isReaction }
        guard boundary?.isSettled != false else { return }
        prompt = id
        oldChildren = Set(thread.childSessions.map(\.id))
        latestBoundary = boundary?.id
        sawPrompt = false
        sawRunning = false
    }

    func activity(_ running: Bool, in chat: String) {
        guard self.chat == chat, prompt != nil, !drawn, collection == nil else { return }
        if running { sawRunning = true }
        else if sawRunning && !awaitsLaunchReceipts { stop() }
    }

    func rememberSource(_ owner: UUID, frame: @escaping () -> CGRect) {
        sourceOwner = owner
        source = frame
    }

    func forgetSource(_ owner: UUID) {
        // The saved prompt can appear before its optimistic copy disappears.
        guard sourceOwner == owner else { return }
        sourceOwner = nil
        source = nil
        if drawn { stop() }
    }

    static func ownerTurn(in history: [OCMessage], prompt: String, after boundary: String?) -> ArraySlice<OCMessage>? {
        guard let owner = history.lastIndex(where: { $0.type == "user" || ($0.type == "synthetic" && !$0.isReaction) }),
              history[owner].id == prompt, history[owner].type == "user",
              OCMessage.sentByOwner(history[owner].raw),
              history[..<owner].last(where: { !$0.isReaction })?.id == boundary else { return nil }
        return history.suffix(from: history.index(after: owner))
    }

    func arrivals(in thread: OCThread, history: [OCMessage], workers: [OCSession], active: Set<String>) {
        guard let prompt, chat == thread.id, pane, !drawn, children.count < 3 else { return }
        let started = Set(workers.lazy.filter { $0.parentID == thread.id && active.contains($0.id) }.map(\.id))
            .subtracting(oldChildren)
        awaitsLaunchReceipts = started.contains { !children.contains($0) }
        guard !started.isEmpty else { return }

        // Only a tool receipt in the newly read owner turn can connect a task to this prompt.
        guard let turn = Self.ownerTurn(in: history, prompt: prompt, after: latestBoundary) else {
            if sawPrompt { stop() }
            return
        }
        sawPrompt = true
        for row in turn where row.type == "assistant" {
            for part in row.parts where part.type == "tool" {
                if let receipt = OCToolCard.taskReceipt(part.raw), receipt.isLaunch, started.contains(receipt.id),
                   !children.contains(receipt.id) {
                    children.append(receipt.id)
                    if children.count == 3 { break }
                }
            }
            if children.count == 3 { break }
        }
        awaitsLaunchReceipts = children.count < 3 && started.contains { !children.contains($0) }
        guard !children.isEmpty, collection == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .rightMouseDown,
                                                            .otherMouseDown, .gesture]) { [weak self] event in
            self?.stop()
            return event
        }
        collection = Task { @MainActor [weak self, weak thread] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            guard let self, let thread else { return }
            guard !thread.sending, thread.connected, !thread.snapshotTimedOut, thread.composer.isEmpty,
                  Self.ownerTurn(in: thread.rows, prompt: prompt, after: self.latestBoundary) != nil
            else { return self.stop() }
            self.draw()
        }
    }

    func stop() {
        collection?.cancel()
        collection = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        prompt = nil
        awaitsLaunchReceipts = false
        sourceOwner = nil
        source = nil
        oldChildren.removeAll(keepingCapacity: true)
        children.removeAll(keepingCapacity: true)
        watchedBoard?.stopWatchingRows()
        watchedBoard = nil
        surface?.removeStroke()
    }

    private func draw() {
        guard let surface, surface.window?.isKeyWindow == true, let bubble = source?(), let viewport = transcriptArea?(),
              let overlay = overlayArea?(), viewport.contains(bubble), let board else { return stop() }
        let endpoints = children.compactMap { id in board.visibleFrame(of: id).map { (id, $0) } }
        let rows = endpoints.map(\.1).sorted { $0.minY < $1.minY }
        guard rows.count == children.count, let first = rows.first, let last = rows.last else { return stop() }

        // The chat caps its column at 760 points. Keep the loop entirely in the blank lane beside it.
        let inkEdge = viewport.midX + min(760, viewport.width) / 2 - 16
        let notch = viewport.maxX - 4
        guard notch - inkEdge >= 78, bubble.maxX >= inkEdge - 2,
              (first.minY..<last.maxY).overlaps(viewport.minY..<viewport.maxY),
              bubble.minY >= viewport.minY + 106 else { return stop() }

        guard board.watchRows(Dictionary(uniqueKeysWithValues: endpoints), cancel: { [weak self] in self?.stop() })
        else { return stop() }
        watchedBoard = board
        drawn = true
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x - overlay.minX, y: y - overlay.minY) }
        let joinY = ((first.minY + last.minY) / 2) + 20
        let startX = bubble.maxX - 1
        let width = notch - startX
        // Meet the bubble's rounded right edge without backing into its text column.
        let startY = min(bubble.midY, bubble.minY + 22)
        let stem = CGMutablePath()
        stem.move(to: p(startX, startY))
        stem.addCurve(to: p(startX + width * 0.77, joinY + 35),
                      control1: p(startX, startY - 36), control2: p(startX + width * 0.81, joinY + 81))
        stem.addCurve(to: p(startX + width * 0.65, joinY + 40),
                      control1: p(startX + width * 0.72, joinY + 1), control2: p(startX + width * 0.35, joinY + 31))
        stem.addCurve(to: p(notch, joinY), control1: p(startX + width * 0.86, joinY + 46), control2: p(notch - 9, joinY + 15))
        surface.play(stem: stem, fork: p(notch, joinY), ends: rows.map { p($0.minX + 9, $0.minY + 20) }) {
            [weak self] in self?.stop()
        }
    }

    final class Surface: NSView {
        private var stroke: CALayer?
        private var generation: UUID?
        var darkPalette = false
        var onDisruption: (@MainActor () -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        private var finished: (@MainActor () -> Void)?

        override func resizeSubviews(withOldSize oldSize: NSSize) {
            super.resizeSubviews(withOldSize: oldSize)
            if oldSize != bounds.size { disrupt() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { disrupt() }
        }

        private func disrupt() {
            if finished != nil { finishStroke() }
            else { onDisruption?() }
        }

        func removeStroke() {
            finished = nil
            generation = nil
            stroke?.removeFromSuperlayer()
            stroke = nil
        }

        private func finishStroke() {
            let callback = finished
            removeStroke()
            callback?()
        }

        func play(stem: CGPath, fork: CGPoint, ends: [CGPoint], finished: @escaping @MainActor () -> Void) {
            removeStroke()
            self.finished = finished
            let generation = UUID()
            self.generation = generation
            wantsLayer = true
            let ink = darkPalette
                ? NSColor(srgbRed: 1, green: 149 / 255, blue: 109 / 255, alpha: 1).cgColor
                : NSColor(srgbRed: 183 / 255, green: 67 / 255, blue: 33 / 255, alpha: 1).cgColor
            let group = CALayer()
            group.frame = bounds
            // The hosting view already supplies top-down coordinates.
            layer?.addSublayer(group)
            stroke = group
            func mark(_ path: CGPath, delay: Double, span: Double) {
                let line = CAShapeLayer()
                line.path = path
                line.strokeColor = ink
                line.fillColor = nil
                line.lineWidth = 2.25
                line.lineCap = .round
                group.addSublayer(line)
                let draw = CABasicAnimation(keyPath: "strokeEnd")
                draw.fromValue = 0
                draw.toValue = 1
                draw.beginTime = line.convertTime(CACurrentMediaTime(), from: nil) + delay
                draw.duration = span
                draw.fillMode = .backwards
                draw.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.03, 0.37, 1)
                line.add(draw, forKey: "pen")
            }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.finishStroke()
                }
            }
            mark(stem, delay: 0, span: 0.32)
            for (index, end) in ends.enumerated() {
                let branch = CGMutablePath()
                branch.move(to: fork)
                branch.addCurve(to: CGPoint(x: end.x - 9, y: end.y),
                                control1: CGPoint(x: fork.x + 9, y: fork.y + (end.y - fork.y) * 0.38),
                                control2: CGPoint(x: end.x - 26, y: end.y))
                mark(branch, delay: [0.318, 0.358, 0.386][index], span: [0.18, 0.094, 0.174][index])
                let touch = CAShapeLayer()
                touch.bounds = CGRect(x: 0, y: 0, width: 25.4, height: 25.4)
                touch.position = end
                touch.path = CGPath(ellipseIn: touch.bounds, transform: nil)
                touch.strokeColor = ink
                touch.fillColor = nil
                touch.lineWidth = 1.6
                group.addSublayer(touch)
                let arrive = CAKeyframeAnimation(keyPath: "opacity")
                arrive.values = [0, 0.92, 1]
                arrive.keyTimes = [0, 0.5, 1]
                arrive.beginTime = touch.convertTime(CACurrentMediaTime(), from: nil) + [0.482, 0.444, 0.548][index]
                arrive.duration = 0.15
                arrive.fillMode = .backwards
                touch.add(arrive, forKey: "touch")
            }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, 0.04, 0.8, 1]
            fade.duration = 1
            group.opacity = 0
            group.add(fade, forKey: "thread")
            CATransaction.commit()
        }
    }
}

struct OCMacLassoOverlay: NSViewRepresentable {
    let lasso: OCMacLasso
    func makeNSView(context: Context) -> OCMacLasso.Surface {
        let view = OCMacLasso.Surface()
        view.darkPalette = context.environment.duetPalette.nightInk
        view.onDisruption = { [weak lasso] in lasso?.stop() }
        lasso.surface = view
        return view
    }
    func updateNSView(_ view: OCMacLasso.Surface, context: Context) {
        view.darkPalette = context.environment.duetPalette.nightInk
    }
}

struct OCMacLassoFrame: View {
    let keep: (UUID, @escaping () -> CGRect) -> Void
    var forget: (UUID) -> Void = { _ in }
    @State private var owner = UUID()

    var body: some View {
        GeometryReader { proxy in
            Color.clear.onAppear { keep(owner) { proxy.frame(in: .global) } }
                .onDisappear { forget(owner) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
#endif
