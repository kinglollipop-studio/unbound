#if os(macOS)
import AppKit
import SwiftUI
import Synchronization
import Testing
import WebKit
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCArtifactPreviewRetryMacTests {
    @Test func aFailedSecondaryFileDoesNotShowTheSavedEntry() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        defer { fixture.close() }
        fixture.showDetail()
        try await fixture.page("First preview")
        fixture.update(title: "First preview", missingFile: "secondary.html")

        // Reopen the same publication at a different file, as a saved reader can.
        // Its warm entry belongs to index.html, not to this selection.
        fixture.showDetail(readingPath: "secondary.html")
        let _: Bool = try await fixture.until("the secondary file failure, with no entry preview") {
            guard fixture.secondaryReads == 1, fixture.control("artifacts.detail.file-problem", actionable: false) != nil,
                  fixture.pages.isEmpty else { return nil }
            return true
        }
    }

    @Test(arguments: [false, true])
    func aSavedPreviewOffersRetryAndRegainsLiveControls(_ reconnect: Bool) async throws {
        let fixture = try PreviewRetryFixture(deck: false, answersSession: "ses_author")
        defer { fixture.close() }
        let workspace = try #require(fixture.workspace)
        workspace.isOnline = true
        fixture.showDetail()
        try await fixture.page("First preview")
        _ = try await fixture.until("the verified page's Share button") {
            fixture.control("artifacts.detail.share")
        }

        fixture.update(title: "Live preview again")
        fixture.setUnavailable(503)
        workspace.isOnline = !reconnect
        fixture.showDetail(opening: 1)
        let retry = try await fixture.until("a retry alongside the saved page") {
            fixture.control("artifacts.preview.retry")
        }
        try await fixture.page("First preview")
        #expect(fixture.control("artifacts.detail.share") == nil)

        fixture.setUnavailable(200)
        if reconnect { workspace.isOnline = true }
        else { try #require(fixture.press(retry)) }

        try await fixture.page("Live preview again")
        _ = try await fixture.until("Share after verification succeeds again") {
            fixture.control("artifacts.detail.share")
        }
    }

    @Test func aSavedPreviewRecoversWhenTheStreamReconnectsWhileHealthStaysOnline() async throws {
        let fixture = try PreviewRetryFixture(deck: false, answersSession: "ses_author")
        defer { fixture.close() }
        let workspace = try #require(fixture.workspace)
        workspace.isOnline = true
        fixture.showDetail()
        try await fixture.page("First preview")

        fixture.update(title: "Live preview again")
        fixture.setUnavailable(503)
        fixture.showDetail(opening: 1)
        _ = try await fixture.until("a saved preview with its retry button") {
            fixture.control("artifacts.preview.retry")
        }
        fixture.setUnavailable(200)
        workspace.visitorChanges.accept(["type": "server.connected"])

        try await fixture.page("Live preview again")
        #expect(workspace.isOnline)
    }

    @Test func aVisitorInboxChecksItsSourceAgainOnReconnect() async throws {
        let fixture = try PreviewRetryFixture(deck: false, answersSession: "ses_author")
        defer { fixture.close() }
        let workspace = try #require(fixture.workspace)
        fixture.setUnavailable(503)
        fixture.host.rootView = AnyView(Color.clear
            .modifier(OCVisitorFeedback(workspace: workspace, item: fixture.item, showChat: {})))
        _ = try await fixture.until("the visitor comments failure bar") {
            fixture.control("artifacts.visitor-comments")
        }
        let reads = fixture.reads
        fixture.setUnavailable(200)
        workspace.isOnline = true
        let _: Bool = try await fixture.until("a fresh read that clears the failed visitor comments bar") {
            fixture.reads > reads && fixture.control("artifacts.visitor-comments") == nil ? true : nil
        }
    }

    @Test func anOpenVisitorPanelKeepsTheCurrentVersionUntilItCloses() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        defer { fixture.close() }
        fixture.showDetail(visitorPanelOpen: true)
        try await fixture.page("First preview")
        let original = try #require(fixture.pages.last)
        let reads = fixture.reads
        fixture.update(title: "Second preview")
        fixture.showDetail(changes: 1, visitorPanelOpen: true)
        let _: Bool = try await fixture.until("the artifact change check") { fixture.reads > reads ? true : nil }
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.pages.contains { $0 === original }, "Reloading replaced the page while the visitor panel was open.")
        try await fixture.page("First preview")

        fixture.showDetail(changes: 1, visitorPanelOpen: false)
        try await fixture.page("Second preview", excluding: [original])
    }

    @Test func anOwnerCommentKeepsThePageOnTheVersionItWasWrittenOn() async throws {
        let fixture = try PreviewRetryFixture(deck: false, answersSession: "ses_author")
        defer { fixture.close() }
        let comments = OCArtifactComments.open(fixture.item, profile: fixture.hostName)
        defer { comments.cancel() }
        fixture.showDetail()
        try await fixture.page("First preview")
        let original = try #require(fixture.pages.last)
        comments.beginPicking(publicationUpdated: nil)
        comments.choose(.wholePage("index.html"))
        comments.text = "Keep this unsent note."
        #expect(comments.hasDraft)

        // The old reader's page must stay mounted during the change check.
        let reads = fixture.reads
        fixture.update(title: "Second preview")
        fixture.showDetail(changes: 1)
        let _: Bool = try await fixture.until("the artifact change check") { fixture.reads > reads ? true : nil }
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.pages.contains { $0 === original })
        #expect(comments.text == "Keep this unsent note.")
        try await fixture.page("First preview")

        comments.cancel()
        comments.picking = false
        try await fixture.page("Second preview", excluding: [original])
    }

    @Test func liveUpdatesDoNotDismissAnOpenSharePanel() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        defer { fixture.close() }
        fixture.showDetail()
        try await fixture.page("First preview")
        let share = try await fixture.until("the Share button") {
            fixture.control("artifacts.detail.share")
        }
        try #require(fixture.press(share))
        _ = try await fixture.until("the open Share panel") {
            fixture.control("artifacts.share", actionable: false)
        }

        let reads = fixture.reads
        fixture.update(title: "Second preview")
        fixture.showDetail(changes: 1)
        let _: Bool = try await fixture.until("the artifact change check") { fixture.reads > reads ? true : nil }
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.control("artifacts.share", actionable: false) != nil)
        try await fixture.page("First preview")
    }

    @Test func changingVisitorDockWidthDoesNotDismantleItsEditor() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        defer { fixture.close() }
        var arrivals = 0
        var departures = 0
        func show(floating: Bool) {
            fixture.host.rootView = AnyView(Color.clear.modifier(OCVisitorReaderDock {
                TextField("Owner note", text: .constant(""))
                    .onAppear { arrivals += 1 }
                    .onDisappear { departures += 1 }
            } floating: { floating } typing: { true } paper: { nil } opened: { true }))
        }
        show(floating: true)
        let _: Bool = try await fixture.until("the opened dock") { arrivals == 1 ? true : nil }
        show(floating: false)
        try await Task.sleep(for: .milliseconds(300))
        show(floating: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(arrivals == 1)
        #expect(departures == 0)
    }

    @Test(arguments: [401, 403, 404, 410])
    func aPublicationThatBecomesUnavailableWithholdsPreviewAndShare(_ status: Int) async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        defer { fixture.close() }
        fixture.showDetail()
        try await fixture.page("First preview")
        let _: NSObject = try await fixture.until("Share before the publication is unavailable") {
            fixture.control("artifacts.detail.share")
        }
        fixture.setUnavailable(status)
        fixture.showDetail(changes: 1)
        let _: NSObject = try await fixture.until("retry instead of the previous preview or Share") {
            guard fixture.pages.isEmpty, fixture.control("artifacts.detail.share") == nil else { return nil }
            return fixture.control("artifacts.preview.retry")
        }
    }

    @Test func aFailedConversationPictureRetriesTheSameArtifact() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        let workspace = OCWorkspace(api: fixture.api, profile: fixture.hostName)
        workspace.isOnline = true
        defer { workspace.deactivate(); fixture.close() }
        let cardID = "message.artifact.art_preview"
        var opened: OCArtifactItem.Source?
        fixture.host.rootView = AnyView(ScrollView {
            OCArtifactCard(artifact: .init(publication: "art_preview", title: "Fixture"),
                           workspace: workspace, delivery: .init(session: "ses_preview", message: "msg_preview"),
                           isVisible: true, open: { opened = $0.source })
        })

        let first = try await fixture.until("the conversation page") { fixture.pages.first }
        let failed = try #require(first.navigationDelegate as? OCArtifactPage.Coordinator)
        let lateFailure = failed.page.onFailure
        failed.fail()

        let retry = try await fixture.until("the failed card says it can retry") {
            fixture.control(cardID, value: "Couldn’t load. Tap to try again.")
        }
        #expect(fixture.reads == 1)
        #expect(opened == nil)
        try #require(fixture.press(retry))

        try await fixture.page("First preview", excluding: [first])
        lateFailure?()
        let recovered = try await fixture.until("the healthy card opens the artifact") {
            fixture.control(cardID, value: "Web page")
        }
        #expect(fixture.reads == 2)
        try #require(fixture.press(recovered))
        #expect(opened == .published("art_preview"))
    }

    @Test func aPictureThatFailsAgainStillLetsTheCardOpenItsArtifact() async throws {
        let fixture = try PreviewRetryFixture(deck: false)
        let workspace = OCWorkspace(api: fixture.api, profile: fixture.hostName)
        workspace.isOnline = true
        defer { workspace.deactivate(); fixture.close() }
        let cardID = "message.artifact.art_preview"
        var opened: OCArtifactItem.Source?
        fixture.host.rootView = AnyView(ScrollView {
            OCArtifactCard(artifact: .init(publication: "art_preview", title: "Fixture"),
                           workspace: workspace, delivery: .init(session: "ses_preview", message: "msg_preview"),
                           isVisible: true, open: { opened = $0.source })
        })

        let first = try await fixture.until("the conversation page") { fixture.pages.first }
        (first.navigationDelegate as? OCArtifactPage.Coordinator)?.fail()
        let retry = try await fixture.until("the failed card says it can retry") {
            fixture.control(cardID, value: "Couldn’t load. Tap to try again.")
        }
        try #require(fixture.press(retry))
        try await fixture.page("First preview", excluding: [first])
        let second = try #require(fixture.pages.first { $0 !== first })
        (second.navigationDelegate as? OCArtifactPage.Coordinator)?.fail()

        let card = try await fixture.until("the card offers the artifact itself") {
            fixture.pages.isEmpty ? fixture.control(cardID, value: "Web page") : nil
        }
        try #require(fixture.press(card))
        #expect(opened == .published("art_preview"))

        // The retry belongs to the failed version, not to the card for all future edits.
        fixture.update(title: "Revised preview")
        workspace.artifactsChanged()
        try await fixture.page("Revised preview", excluding: [first, second])
        let revised = try #require(fixture.pages.first { $0 !== first && $0 !== second })
        (revised.navigationDelegate as? OCArtifactPage.Coordinator)?.fail()
        let revisedRetry = try await fixture.until("a revised picture gets its own retry") {
            fixture.control(cardID, value: "Couldn’t load. Tap to try again.")
        }
        try #require(fixture.press(revisedRetry))
        try await fixture.page("Revised preview", excluding: [first, second, revised])
    }

    @Test func aFailedDeckLoadsAgainOnlyWhenItsRetryIsPressed() async throws {
        let fixture = try PreviewRetryFixture(deck: true)
        defer { fixture.close() }
        fixture.showDetail()
        let first = try await fixture.until("both copies of the deck") {
            fixture.pages.count == 2 ? fixture.pages : nil
        }
        let coordinators = first.compactMap { $0.navigationDelegate as? OCArtifactPage.Coordinator }
        try #require(coordinators.count == 2)
        // Only the reader has the mark callback. Losing the other web view must
        // leave the reader and its numbered slide controls usable.
        let copy = try #require(coordinators.first { $0.page.onMark == nil })
        let reader = try #require(coordinators.first { $0.page.onMark != nil })
        copy.fail()
        try await fixture.page("First preview")
        #expect(fixture.control("artifacts.preview.retry") == nil)

        let reads = fixture.reads
        reader.fail()

        let retry = try await fixture.until("the existing Try again control") {
            fixture.control("artifacts.preview.retry")
        }
        #expect(fixture.reads == reads)
        #expect(fixture.pages.isEmpty)
        try #require(fixture.press(retry))

        try await fixture.page("First preview", excluding: first)
        #expect(fixture.control("artifacts.preview.retry") == nil)
        #expect(fixture.reads == reads + 1)
    }

    @Test func aBackgroundRevisionKeepsUnsentAnswersOnTheOpenPage() async throws {
        let fixture = try PreviewRetryFixture(deck: false, answersSession: "ses_author")
        defer { fixture.close() }
        let html = """
        <p>First preview</p>
        <label for="pick">Which color?</label><input id="pick">
        <script>
        window.saveAnswer = () => window.webkit.messageHandlers.unboundAnswers.postMessage(
          JSON.stringify({action: 'save', answers: [{id: 'pick', question: 'Which color?', answer: 'Blue'}]}));
        </script>
        """
        fixture.update(title: "First preview", body: html)
        fixture.showDetail()
        try await fixture.page("First preview")
        let view: WKWebView = try #require(fixture.pages.last)
        _ = try await view.callAsyncJavaScript("return await window.saveAnswer();", arguments: [:], in: nil, contentWorld: .page)
        let _: Bool = try await fixture.until("the answers dock after saving an answer") {
            fixture.control("artifacts.answers.summary", actionable: false) != nil ? true : nil
        }

        let reads = fixture.reads
        fixture.update(title: "Second preview")
        fixture.showDetail(changes: 1)
        let _: Bool = try await fixture.until("the artifact change check") {
            fixture.reads > reads ? true : nil
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.control("artifacts.answers.summary", actionable: false) != nil, "Reloading replaced the page while answers were on it.")
        let text = try? await fixture.pages.last?.callAsyncJavaScript(
            "return document.querySelector('p')?.textContent", arguments: [:], in: nil, contentWorld: .defaultClient)
        #expect(text as? String == "First preview")
    }

    @Test(arguments: [false, true])
    func anObsoleteDeckFailureDoesNotReplaceARevisedOrDifferentFile(_ replacesFile: Bool) async throws {
        let fixture = try PreviewRetryFixture(deck: true)
        defer { fixture.close() }
        fixture.showDetail()
        let first = try await fixture.until("both copies of the first deck") {
            fixture.pages.count == 2 ? fixture.pages : nil
        }
        let callbacks = first.compactMap { ($0.navigationDelegate as? OCArtifactPage.Coordinator)?.page.onFailure }
        try await fixture.page("First preview")
        #expect(fixture.control("artifacts.preview.retry") == nil)

        fixture.update(title: "Revised preview", path: replacesFile ? "revised.html" : "index.html")
        fixture.showDetail(changes: 1)
        try await fixture.page("Revised preview", excluding: first)
        // Keep the old closures, not just the coordinators: dismantling a web view
        // already clears its delegate, but a result for its old file must still be harmless.
        #expect(!callbacks.isEmpty)
        for fail in callbacks { fail() }

        try await fixture.page("Revised preview", excluding: first)
        #expect(fixture.control("artifacts.preview.retry") == nil)
    }
}

/// Real SwiftUI and WebKit, with only OpenCode's HTTP response replaced.
@MainActor private final class PreviewRetryFixture {
    let hostName: String
    let api: OCAPI
    let item: OCArtifactItem
    let workspace: OCWorkspace?
    let actions: OCArtifactActions?
    private let answersSession: String?
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    private let window: NSWindow
    private let deck: Bool
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

    init(deck: Bool, answersSession: String? = nil) throws {
        let hostName = "artifact-retry-\(UUID().uuidString.lowercased()).invalid"
        self.hostName = hostName
        self.deck = deck
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewRetryWire.self]
        api = try OCAPI(baseURL: #require(URL(string: "https://\(hostName)")), token: "fixture-only",
                        transport: URLSession(configuration: configuration))
        self.answersSession = answersSession
        var published = PreviewRetryWire.info
        if let answersSession { published["sessionID"] = .string(answersSession) }
        item = try #require(OCArtifactItem(published: published, workspace: nil))
        if answersSession != nil {
            let workspace = OCWorkspace(api: api, profile: hostName)
            self.workspace = workspace
            actions = OCArtifactActions(workspace: workspace, item: item, arrive: {})
        } else {
            workspace = nil
            actions = nil
        }
        _ = NSApplication.shared
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        window = NSWindow(contentRect: CGRect(x: bounds.maxX + 1024, y: bounds.maxY + 1024, width: 720, height: 520),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        host.wantsLayer = true
        window.contentView = host
        window.orderBack(nil)
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        update(title: "First preview")
    }

    func close() {
        window.contentView = nil
        window.close()
        workspace?.deactivate()
        api.transport.retire()
        _ = PreviewRetryWire.fixtures.withLock { $0.removeValue(forKey: hostName) }
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    func update(title: String, path: String = "index.html", missingFile: String? = nil, body: String? = nil) {
        let html = body ?? (deck ? "<section class='slide'>\(title)</section><section class='slide'>Second slide</section>" : "<p>\(title)</p>")
        PreviewRetryWire.fixtures.withLock {
            $0[hostName] = .init(path: path, html: html, reads: $0[hostName]?.reads ?? 0, missingFile: missingFile,
                                 session: answersSession)
        }
    }

    var reads: Int { PreviewRetryWire.fixtures.withLock { $0[hostName]?.reads ?? 0 } }
    var secondaryReads: Int { PreviewRetryWire.fixtures.withLock { $0[hostName]?.secondaryReads ?? 0 } }

    func setUnavailable(_ status: Int) { PreviewRetryWire.fixtures.withLock { $0[hostName]?.status = status } }

    func showDetail(changes: UInt64 = 0, readingPath: String? = nil, opening: Int = 0,
                    visitorPanelOpen: Bool = false) {
        let reading = readingPath.map { OCArtifactReading(.init(path: $0)) }
        host.rootView = AnyView(OCArtifactDetail(library: OCArtifactLibrary(api: api), item: item, actions: actions,
                                                 changes: changes, pane: OCArtifactPane(close: {}))
            .environment(\.ocArtifactReading, reading)
            .environment(\.ocArtifactCommentCovered, visitorPanelOpen)
            .id(readingPath).id(opening))
    }

    var pages: [WKWebView] {
        func find(_ view: NSView) -> [WKWebView] {
            if let web = view as? WKWebView { return [web] }
            return view.subviews.flatMap(find)
        }
        return find(host)
    }

    func control(_ name: String, value: String? = nil, actionable: Bool = true) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func find(_ node: Any, depth: Int) -> NSObject? {
            guard depth < 45, let element = node as? NSObject, seen.insert(ObjectIdentifier(element)).inserted else { return nil }
            func read(_ selector: Selector) -> Any? {
                guard element.responds(to: selector) else { return nil }
                return element.perform(selector)?.takeUnretainedValue()
            }
            if read(#selector(NSAccessibilityProtocol.accessibilityIdentifier)) as? String == name,
               value == nil || read(#selector(NSAccessibilityProtocol.accessibilityValue)) as? String == value,
               !actionable || element.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)) {
                return element
            }
            for child in read(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [] {
                if let result = find(child, depth: depth + 1) { return result }
            }
            return nil
        }
        if let element = find(window, depth: 0) ?? find(host, depth: 0) { return element }
        for child in window.childWindows ?? [] {
            if let element = find(child, depth: 0) { return element }
        }
        return nil
    }

    func press(_ element: NSObject) -> Bool {
        let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard element.responds(to: selector), let implementation = element.method(for: selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(implementation, to: Press.self)(element, selector).boolValue
    }

    func until<Result>(_ description: String, _ condition: @MainActor () async -> Result?) async throws -> Result {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            if let result = await condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        let result = await condition()
        return try #require(result, "Timed out waiting for \(description)")
    }

    func page(_ title: String, excluding old: [WKWebView] = []) async throws {
        let _: WKWebView = try await until(title) {
            for view in pages where view.url != nil && !old.contains(where: { $0 === view }) {
                if deck, (view.navigationDelegate as? OCArtifactPage.Coordinator)?.page.onMark == nil { continue }
                let text = try? await view.callAsyncJavaScript("return document.querySelector('section.slide, p')?.textContent",
                                                               arguments: [:], in: nil, contentWorld: .defaultClient)
                if text as? String == title { return view }
            }
            return nil
        }
    }
}

private final class PreviewRetryWire: URLProtocol {
    struct Fixture: Sendable {
        let path: String
        let html: String
        var reads: Int
        var missingFile: String?
        var secondaryReads = 0
        var status = 200
        var session: String? = nil

        var publication: OCValue {
            var info = PreviewRetryWire.info
            info["entry"] = .string(path)
            if let session { info["sessionID"] = .string(session) }
            let omitted = missingFile.map { [$0: OCValue.number(1)] } ?? [:]
            return ["data": ["info": info, "files": .object([path: .string(html)]), "omitted": .object(omitted)]]
        }
    }

    static let fixtures = Mutex([String: Fixture]())
    static let info: OCValue = ["id": "art_preview", "entry": "index.html", "title": "Fixture", "provider": "local"]

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url, let host = url.host,
           Self.fixtures.withLock({ fixtures -> Bool in
               guard let path = fixtures[host]?.missingFile, url.path == "/api/experimental/artifacts/art_preview/view/" + path
               else { return false }
               fixtures[host]?.secondaryReads += 1
               return true
           }) {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        guard let url = request.url, let host = url.host, url.path == "/api/experimental/artifacts/art_preview",
              let fixture = Self.fixtures.withLock({ fixtures -> Fixture? in
                  fixtures[host]?.reads += 1
                  return fixtures[host]
              }),
              let response = HTTPURLResponse(url: url, statusCode: fixture.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]),
              let body = try? JSONEncoder().encode(fixture.publication)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
