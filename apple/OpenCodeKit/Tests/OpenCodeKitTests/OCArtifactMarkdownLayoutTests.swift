#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCArtifactMarkdownLayoutTests {
    @Test(arguments: [false, true])
    func longMarkdownOpensAndReflowsWithoutBlockingTheReader(_ finished: Bool) async throws {
        let text = Self.markdown(observations: 960)
        let reading = try makeReading(text, finished: finished)
        let host = try MarkdownHost(reader(reading, finished: finished), width: 393)
        defer { host.close() }
        // Time each uninterrupted step, not the time spent awaiting the file.
        let open = try await host.untilPage()
        let reflow = host.resize(width: 740)
        print("MARKDOWN layout: finished=\(finished) bytes=\(text.utf8.count) open=\(open) reflow=\(reflow)")
        #expect(open < .milliseconds(900))
        #expect(reflow < .milliseconds(500))
    }

    @Test(arguments: [300, 1_000], [false, true])
    func aLargeEmbeddedTableDoesNotBlockTheMarkdownReader(_ rows: Int, _ finished: Bool) async throws {
        let text = Self.tableDocument(rows: rows)
        let count = OCTranscriptBlock.parse(text).compactMap { block -> Int? in
            if case .table(let table) = block { return table.rows.count }
            return nil
        }
        try #require(count == [rows])

        let reading = try makeReading(text, finished: finished)
        let host = try MarkdownHost(reader(reading, finished: finished), width: 393)
        defer { host.close() }
        let open = try await host.untilPage()
        let reflow = host.resize(width: 740)
        print("MARKDOWN table: rows=\(rows) finished=\(finished) bytes=\(text.utf8.count) open=\(open) reflow=\(reflow)")
        #expect(open < .milliseconds(900))
        #expect(reflow < .milliseconds(500))
    }

    @Test func aLargeTableKeepsItsCommentAndGivesItsBodyRowsTheirOwnReadingPlaces() throws {
        let columns = "# Field observations\n\n| Name | State |\n| --- | --- |\n"
        let short = OCMarkdownLayout(columns + "| Brass marker | Done |")
        let smallPart = try #require(short.rows.last?.part(path: path))
        #expect(short.anchor(for: smallPart, in: path) == "1")

        let long = OCMarkdownLayout(Self.tableDocument(rows: 1_000))
        let parts = long.rows.compactMap { $0.part(path: path) }.filter { $0.kind == .part }
        #expect(parts == [smallPart])
        #expect(long.anchor(for: smallPart, in: path) == "1.table.header")
        #expect(long.anchors.contains("1.table.999"))
        let old = OCMarkdownPlace(anchor: "1", offset: 800, height: 1_000)
        #expect(long.currentPlace(old).anchor == "1.table.799")
        let savedRow = OCMarkdownPlace(anchor: "1.table.998", offset: 0, height: 36)
        let shortened = OCMarkdownLayout(Self.tableDocument(rows: 90)).currentPlace(savedRow)
        #expect(shortened.anchor == "1")
        #expect(shortened.offset > shortened.height * 0.9)
    }

    @Test func onlyTheNewestSidewaysGestureMovesTheOtherRows() {
        let pan = OCMarkdownTablePan()
        pan.begin(2)
        pan.move(to: 180, limit: 120, from: 2)
        #expect(pan.offset == 120)
        pan.begin(3)
        pan.move(to: 10, limit: 120, from: 2)
        pan.end(2)
        #expect(pan.offset == 120)
        pan.move(to: 25, limit: 120, from: 3)
        pan.end(3)
        pan.move(to: 0, limit: 120, from: 3)
        #expect(pan.offset == 25)
    }

    @Test func aFarTableRowSurvivesResizeAndAColdReader() async throws {
        let text = Self.tableDocument(rows: 1_000)
        let reading = try makeReading(text, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true), width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        try host.move(to: 0.76)
        try await host.settle {
            reading.place.readMarkdown?()?.anchor.hasPrefix("1.table.") == true && host.fraction > 0.65
        }
        let saved = try #require(reading.place.readMarkdown?())
        let index = try #require(saved.anchor.split(separator: ".").last.flatMap { Int($0) })
        #expect(index > 500)
        _ = host.resize(width: 740)
        try await host.settle { reading.place.readMarkdown?()?.anchor == saved.anchor && host.fraction > 0.65 }
        let resized = try #require(reading.place.readMarkdown?())
        #expect(abs(resized.offset - saved.offset(in: resized.height)) < 4)

        let checkpoint = try JSONDecoder().decode(OCArtifactReturn.Reading.self, from: JSONEncoder().encode(reading.saved))
        let restored = try makeReading(text, finished: true, saved: checkpoint)
        let reopened = try MarkdownHost(reader(restored, finished: true), width: 393)
        defer { reopened.close() }
        _ = try await reopened.untilPage()
        try await reopened.settle { restored.place.readMarkdown?()?.anchor == saved.anchor && reopened.fraction > 0.65 }
    }

    @Test func oldTableCommentsStillJumpToTheHeader() async throws {
        let item = try #require(OCArtifactItem(published: info(true), workspace: nil))
        let profile = UUID().uuidString
        let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
        defer { try? FileManager.default.removeItem(at: file) }
        let part = OCArtifactPart(kind: .part, quote: "", place: "which is table 2 from the top", path: path, anchor: "1")
        let notes = ["Verify the distances.", "Confirm the bearings."].map { OCArtifactNote(part: part, text: $0) }
        try OCArtifactComments.writeDraft(notes, to: file)
        let comments = OCArtifactComments(item, profile: profile)
        let layout = OCMarkdownLayout(Self.tableDocument(rows: 1_000))
        let place = OCPagePlace()
        let page = OCArtifactMarkdownReader(layout: layout, title: "Field observations", path: path,
                                            tone: .slate, truncated: false, place: place)
            .environment(comments)
        let host = try MarkdownHost(page, width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        try host.move(to: 0.75)
        try await host.settle { host.fraction > 0.65 }
        comments.open(1)
        try await host.settle {
            host.pixelOffset < 120 && ["0", "1.table.header"].contains(place.readMarkdown?()?.anchor ?? "")
        }
        #expect(comments.part == part)
        #expect(comments.notes.map(\.text) == ["Verify the distances.", "Confirm the bearings."])
    }

    @Test func aFarReadingPlaceSurvivesResizeAndAColdReader() async throws {
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true), width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        try host.move(to: 0.86)
        try await host.settle {
            let block = reading.saved.markdown?.anchor.split(separator: ".").first.flatMap { Int($0) }
            return host.fraction > 0.7 && (block ?? 0) > 500
        }
        let saved = try #require(reading.saved.markdown)
        let block = try #require(Int(saved.anchor.split(separator: ".")[0]))
        #expect(block > 500)

        _ = host.resize(width: 740)
        try await host.settle { host.fraction > 0.65 && reading.place.readMarkdown?()?.anchor == saved.anchor }
        let resized = try #require(reading.place.readMarkdown?())
        #expect(abs(resized.offset - saved.offset(in: resized.height)) < 4)

        let checkpoint = try JSONDecoder().decode(OCArtifactReturn.Reading.self, from: JSONEncoder().encode(reading.saved))
        let restored = try makeReading(Self.markdown, finished: true, saved: checkpoint)
        let reopened = try MarkdownHost(reader(restored, finished: true), width: 393)
        defer { reopened.close() }
        _ = try await reopened.untilPage()
        try await reopened.settle { reopened.fraction > 0.65 && restored.place.readMarkdown?()?.anchor == saved.anchor }
        let reappeared = try #require(restored.place.readMarkdown?())
        #expect(abs(reappeared.offset - resized.offset(in: reappeared.height)) < 4)
        #expect(abs((restored.saved.nativeScroll ?? 0) - reopened.pixelOffset) < 4)
    }

    @Test func turningThereAndBackEndsAtTheSameLine() async throws {
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true), width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        for fraction in [0.31, 0.58, 0.83] {
            try host.move(to: fraction)
            try await host.settle { abs(host.fraction - fraction) < 0.05 }
            // Not the scroll offset: that rests on guesses about rows that aren't laid out.
            let line = try #require(reading.place.readMarkdown?())
            for _ in 0..<2 {
                _ = host.resize(width: 740, height: 350)
                try await host.settle {
                    guard let there = reading.place.readMarkdown?(), there.anchor == line.anchor else { return false }
                    return abs(there.offset - line.offset(in: there.height)) < 1.5
                }
                #expect(reading.saved.markdown == line)
                _ = host.resize(width: 393)
                try await host.settle { reading.place.readMarkdown?()?.anchor == line.anchor }
                let back = try #require(reading.place.readMarkdown?())
                #expect(abs(back.offset - line.offset) < 1.5)
                #expect(reading.saved.markdown == line)
            }
        }
    }

    /// iOS lays the page out again for its app-switcher picture, and moves a sideways one by 28 points.
    @Test(arguments: [393, 740] as [CGFloat])
    func leavingWhileSidewaysKeepsTheLine(returningAt width: CGFloat) async throws {
        let app = AppPhase()
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(InAppPhase(app: app, content: reader(reading, finished: true)), width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        try host.move(to: 0.58)
        try await host.settle { abs(host.fraction - 0.58) < 0.05 }
        let line = try #require(reading.place.readMarkdown?())
        _ = host.resize(width: 740, height: 350)
        try await host.settle { reading.place.readMarkdown?()?.anchor == line.anchor }

        app.phase = .background
        try await host.settle { app.seen == .background }
        let before = host.pixelOffset
        try host.move(by: 28)
        try await host.settle { host.pixelOffset > before + 20 }
        #expect(reading.saved.markdown == line)
        if width != 740 { _ = host.resize(width: width) }
        for phase in [ScenePhase.inactive, .active] {
            app.phase = phase
            try await host.settle { app.seen == phase }
        }
        try await host.settle {
            guard let after = reading.place.readMarkdown?(), after.anchor == line.anchor else { return false }
            return abs(after.offset - line.offset(in: after.height)) < 1.5
        }
        #expect(reading.saved.markdown == line)
    }

    /// On a phone the page also moves without a finger: SwiftUI puts it back at each new layout, and not quite there.
    @Test func onAPhoneOnlyAFingerPicksAnotherLine() async throws {
        let app = AppPhase(), phase = OCMarkdownScrollPhaseDriver()
        phase.touches = true
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(InAppPhase(app: app, content: reader(reading, finished: true).environment(phase)), width: 393)
        defer { host.close() }
        _ = try await host.untilPage()
        for fraction in [0.58, 0.31] {
            try await send(.interacting, to: phase, in: host)
            let start = reading.saved.markdown?.anchor
            try host.move(to: fraction)
            try await host.settle { reading.saved.markdown?.anchor != start }
            try await send(.idle, to: phase, in: host)
            let line = try #require(reading.saved.markdown)
            #expect(line.anchor == reading.place.readMarkdown?()?.anchor)

            for width in [740, 393] as [CGFloat] {
                _ = host.resize(width: width, height: width == 740 ? 350 : 640)
                try await host.settle { reading.place.readMarkdown?()?.anchor == line.anchor }
                if width == 740 { app.phase = .inactive }
                let before = host.pixelOffset
                try host.move(by: 90)
                #expect(host.pixelOffset > before + 80)
                try await host.settle { true }
                #expect(reading.saved.markdown == line)
                app.phase = .active
                try await host.settle { app.seen == .active }
            }
            _ = host.resize(width: 740, height: 350)
            try await host.settle {
                guard let there = reading.place.readMarkdown?(), there.anchor == line.anchor else { return false }
                return abs(there.offset - line.offset(in: there.height)) < 1.5
            }
            _ = host.resize(width: 393)
            try await host.settle { reading.place.readMarkdown?()?.anchor == line.anchor }
        }
    }

    @Test(arguments: [ScrollPhase.tracking, .interacting, .decelerating])
    func aWidthChangeDuringScrollRestoresThePreReflowLineWhenIdle(_ active: ScrollPhase) async throws {
        let phase = OCMarkdownScrollPhaseDriver()
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true).environment(phase), width: 393)
        defer { host.close() }
        let before = try await reflowWhileScrolling(host, place: reading.place, phase: phase, active: active)
        #expect(reading.saved.markdown == before)
        if active == .tracking { try await send(.interacting, to: phase, in: host) }
        if active != .decelerating { try await send(.decelerating, to: phase, in: host) }
        try await send(.idle, to: phase, in: host)
        try await host.settle {
            guard let after = reading.place.readMarkdown?(), after.anchor == before.anchor else { return false }
            return abs(after.offset - before.offset(in: after.height)) < 4
        }
    }

    @Test func aTouchWithoutANewDragDoesNotDiscardTheReadingLine() async throws {
        let phase = OCMarkdownScrollPhaseDriver()
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true).environment(phase), width: 393)
        defer { host.close() }
        let before = try await reflowWhileScrolling(host, place: reading.place, phase: phase, active: .decelerating)
        try await send(.tracking, to: phase, in: host)
        try await send(.idle, to: phase, in: host)
        try await host.settle { reading.place.readMarkdown?()?.anchor == before.anchor }
    }

    @Test func transientPortraitWidthDoesNotReplaceTheLandscapeReadingLine() async throws {
        let phase = OCMarkdownScrollPhaseDriver()
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true).environment(phase), width: 740, height: 350)
        defer { host.close() }
        let before = try await reflowWhileScrolling(host, place: reading.place, phase: phase,
                                                    active: .decelerating, width: 393, height: 640)
        _ = host.resize(width: 740, height: 350)
        try host.move(to: 0.72)
        try await host.settle { host.fraction > 0.65 }
        #expect(reading.saved.markdown == before)
        try await send(.idle, to: phase, in: host)
        try await host.settle {
            guard let after = reading.place.readMarkdown?(), after.anchor == before.anchor else { return false }
            return abs(after.offset - before.offset(in: after.height)) < 4
        }
    }

    @Test func aNewDragWinsOverAnUnsettledResize() async throws {
        let phase = OCMarkdownScrollPhaseDriver()
        let reading = try makeReading(Self.markdown, finished: true)
        let host = try MarkdownHost(reader(reading, finished: true).environment(phase), width: 393)
        defer { host.close() }
        let before = try await reflowWhileScrolling(host, place: reading.place, phase: phase, active: .decelerating)
        try await send(.tracking, to: phase, in: host)
        try await send(.interacting, to: phase, in: host)
        try host.move(to: 0.3)
        try await host.settle {
            host.fraction < 0.36 && reading.place.readMarkdown?()?.anchor != nil
                && reading.place.readMarkdown?()?.anchor != before.anchor
        }
        let dragged = try #require(reading.place.readMarkdown?())
        try await send(.idle, to: phase, in: host)
        try await host.settle { reading.place.readMarkdown?()?.anchor == dragged.anchor }
    }

    @Test(arguments: [false, true])
    func openingACommentFindsItsUnmaterializedLine(_ whileReflowIsDeferred: Bool) async throws {
        let item = try #require(OCArtifactItem(published: info(true), workspace: nil))
        let profile = UUID().uuidString
        let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
        defer { try? FileManager.default.removeItem(at: file) }
        let comments = OCArtifactComments(item, profile: profile)
        let layout = OCMarkdownLayout(Self.markdown)
        let parts = OCMarkdownPage(text: "", title: "Field observations", path: path, prepared: layout).parts
        let distant = try #require(parts.first { $0.anchor == "740" })
        let stale = OCArtifactPart(kind: distant.kind, quote: "The deleted paragraph was about a glacier.",
                                   path: path, anchor: distant.anchor)
        #expect(layout.anchor(for: stale, in: path) == nil)
        #expect(layout.anchor(for: distant, in: path) == "740")
        comments.choose(distant)
        comments.text = "Check the paint on this marker."
        comments.add()
        let place = OCPagePlace()
        let phase = OCMarkdownScrollPhaseDriver()
        let contents = OCArtifactMarkdownReader(layout: layout, title: "Field observations", path: path,
                                                tone: .slate, truncated: false, place: place)
            .environment(comments)
            .environment(phase)
        let host = try MarkdownHost(contents, width: 393)
        defer { host.close() }
        if whileReflowIsDeferred {
            _ = try await reflowWhileScrolling(host, place: place, phase: phase, active: .decelerating)
        } else {
            _ = try await host.untilPage()
            #expect(host.fraction < 0.1)
        }
        comments.open(0)
        if whileReflowIsDeferred {
            _ = host.resize(width: 680, height: 370)
            try await send(.idle, to: phase, in: host)
        }
        try await host.settle {
            let visible = place.readMarkdown?()?.anchor.split(separator: ".").first.flatMap { Int($0) }
            return host.fraction > 0.8 && (730...740).contains(visible ?? -1)
        }
        #expect(comments.part == distant)
    }

    private func reflowWhileScrolling(_ host: MarkdownHost, place: OCPagePlace, phase: OCMarkdownScrollPhaseDriver,
                                      active: ScrollPhase, width: CGFloat = 740, height: CGFloat = 350) async throws -> OCMarkdownPlace {
        _ = try await host.untilPage()
        try host.move(to: 0.52)
        try await host.settle { host.fraction > 0.4 && place.readMarkdown?() != nil }
        try await send(active, to: phase, in: host)
        let before = try #require(place.readMarkdown?())
        _ = host.resize(width: width, height: height)
        // Isolate the product's phase handling from AppKit's own scroll
        // anchoring. A moving clip view can keep the wrong row after reflow.
        try host.move(to: 0.81)
        try await host.settle { host.fraction > 0.72 }
        return before
    }

    private func send(_ event: ScrollPhase, to phase: OCMarkdownScrollPhaseDriver, in host: MarkdownHost) async throws {
        phase.phase = event
        try await host.settle { phase.handled == event }
    }

    private static let markdown = markdown(observations: 400)

    private static func tableDocument(rows: Int) -> String {
        let header = """
            # Field observations

            | Record | Marker | Bearing | Notes | Sheet |
            | :--- | :--- | ---: | :--- | :---: |
            """
        let body = (1...rows).map { row in
            let note = row.isMultiple(of: 7)
                ? "The paint is worn on the north edge; compare with the notes on the next survey."
                : "Paint legible on the ridge marker."
            return "| Entry \(row) | **Brass** marker | \((row * 17) % 360)° | \(note) | [Map \(row)](https://example.invalid/map/\(row)) |"
        }
        return ([header] + body + ["", "End of the field notes."]).joined(separator: "\n")
    }

    private static func markdown(observations: Int) -> String {
        (1...observations).map { index in
            """
            ## Field observation \(index)

            The brass marker at the head of the ridge lists **three survey points**. \
            The copy desk wrote down the bearings in a small blue notebook. \
            [Read the sheet](https://example.invalid/field-sheet) alongside the margin notes \(index).
            """
        }.joined(separator: "\n\n")
    }

    private let path = "fixture.md"

    private func makeReading(_ text: String, finished: Bool, saved: OCArtifactReturn.Reading? = nil) throws -> OCArtifactReading {
        let content: OCValue = ["data": ["info": info(finished), "files": .object([path: .string(text)])]]
        return OCArtifactReading(saved ?? .init(path: path), publication: content)
    }

    private func reader(_ reading: OCArtifactReading, finished: Bool) throws -> some View {
        let endpoint = try #require(URL(string: "https://markdown-fixture.invalid"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineMarkdown.self]
        let api = try OCAPI(baseURL: endpoint, token: "fixture", transport: URLSession(configuration: config))
        let item = try #require(OCArtifactItem(published: info(finished), workspace: nil))
        return OCArtifactDetail(library: OCArtifactLibrary(api: api), item: item, pane: .init(close: {}))
            .environment(\.ocArtifactReading, reading)
            .environment(\.duetPalette, DuetPalette.resolved(for: .light, theme: .unbound))
            .environment(\.colorScheme, .light)
    }

    private func info(_ finished: Bool) -> OCValue {
        ["id": "art_morning_fixture", "title": "Field observations", "entry": .string(finished ? path : "index.html"),
         "provider": "local"]
    }
}

private final class OfflineMarkdown: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

@MainActor @Observable private final class AppPhase {
    var phase: ScenePhase = .active
    @ObservationIgnored var seen: ScenePhase = .active
}

private struct InAppPhase<Content: View>: View {
    let app: AppPhase
    let content: Content
    var body: some View {
        content.environment(\.scenePhase, app.phase).onChange(of: app.phase) { app.seen = app.phase }
    }
}

@MainActor private final class MarkdownHost {
    private let window: NSWindow
    private let view: NSHostingView<AnyView>

    init(_ content: some View, width: CGFloat, height: CGFloat = 640) throws {
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        view = NSHostingView(rootView: AnyView(content))
        view.wantsLayer = true
        window = NSWindow(contentRect: NSRect(x: bounds.maxX + 1024, y: bounds.maxY + 1024, width: width, height: height),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
    }

    func close() { window.contentView = nil; window.close() }

    func untilPage() async throws -> Duration {
        let start = ContinuousClock.now
        var longest: Duration = .zero
        while start.duration(to: .now) < .seconds(24) {
            let before = ContinuousClock.now
            if !window.isVisible { window.orderBack(nil) }
            refresh()
            longest = max(longest, before.duration(to: .now))
            if let scroll = Self.scroll(in: view), let document = scroll.documentView,
               document.frame.height > 2_000 { return longest }
            // SwiftUI can run a layout pass while the test is yielded. Measure that gap too.
            let beforeYield = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(5))
            longest = max(longest, beforeYield.duration(to: .now))
        }
        Issue.record("The fixture document did not become scrollable.")
        throw CocoaError(.fileReadUnknown)
    }

    func resize(width: CGFloat, height: CGFloat = 640) -> Duration {
        let before = ContinuousClock.now
        window.setContentSize(NSSize(width: width, height: height))
        refresh()
        return before.duration(to: .now)
    }

    private var scroll: NSScrollView? { Self.scroll(in: view) }

    var pixelOffset: Double { Double(scroll?.contentView.bounds.minY ?? 0) }

    var fraction: CGFloat {
        guard let scroll, let document = scroll.documentView else { return 0 }
        let range = max(1, document.frame.height - scroll.contentView.bounds.height)
        return scroll.contentView.bounds.minY / range
    }

    func move(to fraction: CGFloat) throws {
        let scroll = try #require(scroll)
        let document = try #require(scroll.documentView)
        let range = max(0, document.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: range * fraction))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func move(by points: CGFloat) throws {
        let scroll = try #require(scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + points))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func settle(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        var stable = 0
        while ContinuousClock.now < deadline {
            refresh()
            stable = condition() ? stable + 1 : 0
            if stable == 4 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The reader did not settle at the expected visible place (scroll fraction: \(fraction)).")
        throw CocoaError(.fileReadUnknown)
    }

    private func refresh() {
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private static func scroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 2_000 { return scroll }
        return view.subviews.lazy.compactMap(scroll(in:)).first
    }
}
#endif
