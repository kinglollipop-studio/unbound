import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import WebKit
@testable import OpenCodeKit

@Test func tableReadsQuotedFieldsAndSortsAmounts() async throws {
    let table = try #require(OCTable(#"""
    \#u{FEFF}Item,Quote,Note
    "Counter, shelves","$9,800","Says ""soon"""
    Permits,"$1,180",
    Fridges,"$12,000","Two
    lines"
    Total,"$22,980",

    """#))
    #expect(table.header == ["Item", "Quote", "Note"])
    #expect(table.rows[0] == ["Counter, shelves", "$9,800", "Says \"soon\""])
    #expect(table.rows[2][2] == "Two\nlines")
    #expect(table.total == ["Total", "$22,980", ""])
    #expect(table.isNumeric(1) && !table.isNumeric(0))
    #expect(try await table.sorted(by: 1, ascending: false).map(\.[0]) == ["Fridges", "Counter, shelves", "Permits"])
    #expect(try await table.sorted(by: 0, ascending: true).map(\.[0]) == ["Counter, shelves", "Fridges", "Permits"])
    // Empty cells stay last in both directions.
    #expect(try await table.sorted(by: 2, ascending: true).last?[0] == "Permits")
    #expect(try await table.sorted(by: 2, ascending: false).last?[0] == "Permits")
}

@Test func tableHandlesTabsShortRowsAndPlainText() throws {
    let table = try #require(OCTable("Name\tCount\r\nEast\t4\r\nWest\r\n"))
    #expect(table.rows == [["East", "4"], ["West", ""]])
    #expect(OCTable("Just a note\nwith two lines") == nil)
    #expect(OCTable("") == nil)
    // One very long row would give every other row as many cells.
    #expect(OCTable("a,b\n" + String(repeating: "1,2\n", count: 100) + String(repeating: ",", count: 5_000) + "x") == nil)
}

@Test func tableNumbersAcceptMoneyAndRejectDates() {
    #expect(OCTable.number("$1,200.50") == 1_200.5)
    #expect(OCTable.number("(45)") == -45)
    #expect(OCTable.number("12%") == 12)
    for text in ["2026-12-23", "Q4", "-", "", "nan"] { #expect(OCTable.number(text) == nil) }
}

@Test func deckNeedsMoreThanOneSlideSection() {
    #expect(OCSlideDeck.count("<section class=\"slide\">A</section><section id=b class='wide slide'>B</section>") == 2)
    #expect(OCSlideDeck.count("<section class=\"slide\">A</section>") == nil)
    #expect(OCSlideDeck.count("<section class=\"slide-title\">A</section><section class=\"slides\">B</section>") == nil)
    #expect(OCSlideDeck.count("<script>'<section class=\"slide\">'</script><!-- <section class=\"slide\"> --><section class=\"slide\">A</section>") == nil)
}

@Test func semicolonTablesReadDecimalCommas() async throws {
    let table = try #require(OCTable("Item;Price\nA;1,5\nB;2\nC;1.200,75\n"))
    #expect(table.isNumeric(1))
    #expect(try await table.sorted(by: 1, ascending: true).map(\.[0]) == ["A", "B", "C"])
}

@Test func tablePicksSeparatorOutsideQuotesAndPrefersTab() throws {
    let tsv = try #require(OCTable("City, state, zip\tAmount\n\"Paris, FR\"\t10\n"))
    #expect(tsv.header == ["City, state, zip", "Amount"])
    #expect(tsv.rows == [["Paris, FR", "10"]])

    let quotedComma = try #require(OCTable("\"Name, full\";Age\nAlice;30\n"))
    #expect(quotedComma.header == ["Name, full", "Age"])
    #expect(quotedComma.rows == [["Alice", "30"]])

    let quotedTab = try #require(OCTable("\"A\tB\",C\n1,2\n"))
    #expect(quotedTab.header == ["A\tB", "C"])
    #expect(quotedTab.rows == [["1", "2"]])

    let doubledQuote = try #require(OCTable("\"A \"\"x, y\"\" z\";B\n1;2\n"))
    #expect(doubledQuote.header == ["A \"x, y\" z", "B"])
    #expect(doubledQuote.rows == [["1", "2"]])

    let spacedQuote = try #require(OCTable("Name; \"Age, yrs, full\"\nAlice;30\n"))
    #expect(spacedQuote.header == ["Name", "Age, yrs, full"])
    #expect(spacedQuote.rows == [["Alice", "30"]])

    let strayQuote = try #require(OCTable("Pipe 1/2\";Length;Note\n1;2;ok\n"))
    #expect(strayQuote.header == ["Pipe 1/2\"", "Length", "Note"])
    #expect(strayQuote.rows == [["1", "2", "ok"]])

    let afterBlank = try #require(OCTable("\u{FEFF}\n   \r\nItem;Price\nA;1,5\n"))
    #expect(afterBlank.header == ["Item", "Price"])
    #expect(afterBlank.rows == [["A", "1,5"]])
}

@Test func semicolonTablesReadThousandsPoints() async throws {
    #expect(OCTable.number("1.234.567", decimalComma: true) == 1_234_567)
    #expect(OCTable.number("1.234", decimalComma: true) == 1_234)
    #expect(OCTable.number("-1.234", decimalComma: true) == -1_234)
    #expect(OCTable.number("(1.234)", decimalComma: true) == -1_234)
    #expect(OCTable.number("€1.234.567", decimalComma: true) == 1_234_567)
    #expect(OCTable.number("1.5", decimalComma: true) == 1.5)
    #expect(OCTable.number("1.25", decimalComma: true) == 1.25)
    #expect(OCTable.number("0.123", decimalComma: true) == 0.123)
    #expect(OCTable.number("1234.567", decimalComma: true) == 1_234.567)
    #expect(OCTable.number("1.2345", decimalComma: true) == 1.2345)
    #expect(OCTable.number("1.23.456", decimalComma: true) == nil)
    #expect(OCTable.number("1.234.", decimalComma: true) == nil)
    #expect(OCTable.number("1.234", decimalComma: false) == 1.234)

    let table = try #require(OCTable("Item;Amount\nA;1.234\nB;200\nC;1.234.567\nD;1.5\n"))
    #expect(table.isNumeric(1))
    #expect(try await table.sorted(by: 1, ascending: true).map(\.[0]) == ["D", "B", "A", "C"])
}

@Test func artifactPageReadsOnlyItsOwnFolder() throws {
    let entry = "site/index.html"
    func path(_ url: String) throws -> String? { OCArtifactSandbox.path(try #require(URL(string: url)), entry: entry) }
    #expect(OCArtifactSandbox.url(entry)?.absoluteString == "unbound-artifact://artifact/site/index.html")
    #expect(try path("unbound-artifact://artifact/site/assets/my%20app.js?v=2") == "site/assets/my app.js")
    #expect(try path("unbound-artifact://artifact/site") == nil)
    #expect(try path("unbound-artifact://artifact/other/secret.txt") == nil)
    #expect(try path("unbound-artifact://artifact/site/%2e%2e/secret.txt") == nil)
    #expect(try path("unbound-artifact://elsewhere/site/app.js") == nil)
    #expect(try path("https://artifact/site/app.js") == nil)
}

@Test func artifactByteRangesAnswerOnlyValidSingleRanges() {
    #expect(OCArtifactSandbox.byteRange(nil, length: 100) == .full)
    #expect(OCArtifactSandbox.byteRange("bytes=10-19", length: 100) == .partial(start: 10, end: 19))
    #expect(OCArtifactSandbox.byteRange("bytes=90-", length: 100) == .partial(start: 90, end: 99))
    #expect(OCArtifactSandbox.byteRange("bytes=-5", length: 100) == .partial(start: 95, end: 99))
    #expect(OCArtifactSandbox.byteRange("bytes=-200", length: 100) == .partial(start: 0, end: 99))
    #expect(OCArtifactSandbox.byteRange("bytes=0-999", length: 100) == .partial(start: 0, end: 99))
    #expect(OCArtifactSandbox.byteRange("bytes=100-", length: 100) == .unsatisfiable)
    #expect(OCArtifactSandbox.byteRange("bytes=5-", length: 0) == .unsatisfiable)
    // Malformed and multi-part ranges are ignored, like a server sending the whole file.
    for header in ["bytes=20-10", "bytes=0-1,4-5", "items=0-1", "bytes=-", "bytes=-0", "bytes=x-9", "bytes=+"] {
        #expect(OCArtifactSandbox.byteRange(header, length: 100) == .full, "\(header)")
    }
    #expect(OCArtifactSandbox.byteRange("bytes=0-0", length: 0) == .unsatisfiable)
}

@Test func artifactPolicyComesBeforeThePageAndNamesNoNetwork() throws {
    let page = try #require(String(data: OCArtifactSandbox.page(Data("<script>run()</script>".utf8)), encoding: .utf8))
    let policy = try #require(page.range(of: "Content-Security-Policy"))
    let script = try #require(page.range(of: "<script>run()"))
    #expect(policy.lowerBound < script.lowerBound)
    #expect(OCArtifactSandbox.policy.hasPrefix("default-src 'none'"))
    for source in ["http:", "https:", "ws:", "wss:", "*"] { #expect(!OCArtifactSandbox.policy.contains(source)) }
    #expect(OCArtifactSandbox.contentType("a/app.js").contains("javascript"))
    #expect(OCArtifactSandbox.contentType("a/page.html") == "text/html; charset=utf-8")
}

@Test func artifactPageIsDarkOnlyWhenItsColorsAllowIt() {
    func start(_ html: String) -> String { String(decoding: OCArtifactSandbox.page(Data(html.utf8)), as: UTF8.self) }
    #expect(start("<h1>Plain</h1>").contains("{color-scheme:light dark}"))
    #expect(start("<style>body{background:#fff6ee}</style>").contains("{color-scheme:light}"))
    #expect(start("<link rel=stylesheet href=a.css>").contains("{color-scheme:light}"))
    #expect(start("<style>@media (prefers-color-scheme:dark){body{background:#000}}</style>").contains("{color-scheme:light dark}"))
}

@Test func artifactPageThatLaysItselfOutGetsTheWholeWidth() {
    func column(_ html: String) -> Bool { String(decoding: OCArtifactSandbox.page(Data(html.utf8)), as: UTF8.self).contains("max-width:42em") }
    #expect(column("<h1>Plain</h1>"))
    #expect(column("<style>body{background:#fff6ee}</style><p>The body rises</p>"))
    #expect(!column("<html lang=en data-look=\"own\"><h1>Game</h1>"))
    #expect(!column("<style>:root{--a:1}\nbody{display:flex}</style>"))
    #expect(!column("<style>html,body{margin:0}</style>"))
    // Laid out inside the body, a page keeps the space around it and loses the column.
    for own in [".cards{display:grid}", ".wrap{ max-width: 1100px }", ".hero{height:100vh}"] {
        #expect(!column("<style>\(own)</style><main>Page</main>"))
        #expect(String(decoding: OCArtifactSandbox.page(Data("<style>\(own)</style>".utf8)), as: UTF8.self).contains("margin:0 auto;padding:24px 20px"))
    }
    #expect(!column("<div style=\"display:flex\">Row</div>"))
    #expect(column("<style>img{max-width:100%} @media (max-width: 600px){p{color:red}}</style><p>Text</p>"))
}

/// Unbound's own look for artifacts is in a layer, and must win over what the app gives a plain page.
@Test @MainActor func artifactStylesInALayerWinOverTheAppsOwn() async throws {
    let view = OCBox<WKWebView>()
    let css = "@layer unbound{:root{color-scheme:light dark}body{max-width:none;padding:0}}"
    let found = await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
        let page = OCArtifactPage(path: "index.html",
                                  html: Data("<html><head><link rel=stylesheet href=unbound.css></head><body>Hello".utf8),
                                  read: { _ in Data(css.utf8) }, onReady: { view in
            Task {
                let result = try? await view.callAsyncJavaScript("""
                const body = getComputedStyle(document.body);
                return [body.maxWidth, body.paddingLeft, getComputedStyle(document.documentElement).colorScheme].join();
                """, arguments: [:], in: nil, contentWorld: .page)
                done.resume(returning: result as? String ?? "failed")
            }
        })
        let coordinator = page.makeCoordinator()
        view.value = page.makeWebView(coordinator)
        view.coordinator = coordinator
    }
    #expect(found == "none,0px,light dark")
}

/// A page can make an empty frame and look there for what was taken from its own window.
@Test @MainActor func artifactPageHasNoPeerConnections() async throws {
    let view = OCBox<WKWebView>()
    let found = await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
        let page = OCArtifactPage(path: "index.html", html: Data("<p>Hello</p>".utf8),
                                  read: { _ in throw URLError(.fileDoesNotExist) }, onReady: { view in
            Task {
                let result = try? await view.callAsyncJavaScript("""
                const frame = document.createElement('iframe');
                document.body.append(frame);
                return [typeof window.RTCPeerConnection, typeof frame.contentWindow.RTCPeerConnection,
                        typeof window[0].webkitRTCPeerConnection].join();
                """, arguments: [:], in: nil, contentWorld: .page)
                done.resume(returning: result as? String ?? "failed")
            }
        })
        let coordinator = page.makeCoordinator()
        view.value = page.makeWebView(coordinator)
        view.coordinator = coordinator
    }
    #expect(found == "undefined,undefined,undefined")
}

/// Holds the page and its coordinator, which a web view does not.
@MainActor private final class OCBox<Value> {
    var value: Value?
    var coordinator: AnyObject?
}

@Test @MainActor func aFailedArtifactNavigationReportsFailureOnce() {
    for provisional in [true, false] {
        var failures = 0
        var ready = false
        let page = OCArtifactPage(path: "drawing.html", html: Data(), read: { _ in Data() },
                                  onReady: { _ in ready = true }, onFailure: { failures += 1 })
        let coordinator = page.makeCoordinator()
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.webView(view, didFail: nil, withError: URLError(.cancelled))
        #expect(failures == 0)
        let error = URLError(.cannotLoadFromNetwork)
        if provisional {
            coordinator.webView(view, didFailProvisionalNavigation: nil, withError: error)
        } else {
            coordinator.webView(view, didFail: nil, withError: error)
        }
        coordinator.webView(view, didFinish: nil)
        coordinator.webViewWebContentProcessDidTerminate(view)
        #expect(failures == 1 && !ready)
    }
}

@Test @MainActor func aPageThatCannotStartReportsFailure() async throws {
    var failed = false
    let page = OCArtifactPage(path: "../drawing.html", html: Data(), read: { _ in Data() },
                              onFailure: { failed = true })
    let coordinator = page.makeCoordinator()
    let view = page.makeWebView(coordinator)
    defer { coordinator.end(view) }
    let deadline = ContinuousClock.now + .seconds(4)
    while !failed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
    #expect(failed && view.url == nil)
}

@Test @MainActor func aLinkedArtifactPageReopensAfterWebKitRestarts() async throws {
    var finished: [URL] = []
    var offset: Double?
    let page = OCArtifactPage(path: "index.html", html: Data("<p>Home</p>".utf8),
                              read: { _ in Data("<div style='height:2200px'>Notes</div>".utf8) }, onReady: { view in
        if let url = view.url { finished.append(url) }
    }, marks: .init(picking: false, marks: [], line: "#222", ink: "#fff"),
                              onMark: { mark, path in
        if case .scroll(let y) = mark, path == "more/notes.html" { offset = y }
    })
    let coordinator = page.makeCoordinator()
    let view = page.makeWebView(coordinator)
    view.frame.size = CGSize(width: 460, height: 360)
    defer { coordinator.end(view) }

    @MainActor func waitForPage(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while finished.count < count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(finished.count == count)
    }

    try await waitForPage(1)
    let linked = try #require(OCArtifactSandbox.url("more/notes.html"))
    try #require(view.load(URLRequest(url: linked)) != nil)
    try await waitForPage(2)
    try #require(finished.last == linked)
    _ = try await view.callAsyncJavaScript("scrollTo(0, 640); return null", arguments: [:], in: nil, contentWorld: .page)
    let deadline = ContinuousClock.now + .seconds(4)
    while offset != 640, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
    try #require(offset == 640)

    coordinator.webViewWebContentProcessDidTerminate(view)
    try await waitForPage(3)
    #expect(finished.last == linked)
    let reopenedOffset = try await view.callAsyncJavaScript("return scrollY", arguments: [:], in: nil, contentWorld: .page)
    #expect(reopenedOffset as? Double == 640)
}

@Test @MainActor func aHealthyPageOnlyResetsItsWebKitRestartLimitOnce() {
    var restarts = OCArtifactPage.RestartLimit()
    let start = Date(timeIntervalSince1970: 100)
    let initial = [restarts.take(at: start), restarts.take(at: start), restarts.take(at: start)]
    #expect(initial == [true, true, false])

    restarts.didFinish(at: start)
    let later = start.addingTimeInterval(11)
    let recovered = [restarts.take(at: later), restarts.take(at: later), restarts.take(at: later)]
    #expect(recovered == [true, true, false])
}

@Test @MainActor func aPieceTellsItsHeightAndADrawingRunsNoCode() async throws {
    let source = "<div style=\"height:321px\"></div><script>document.title = 'ran'</script>"
    for runs in [true, false] {
        let view = OCBox<WKWebView>()
        var heights: [CGFloat] = []
        let title = await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            let page = OCArtifactPage(path: "piece.html", html: Data(source.utf8), read: { _ in throw URLError(.fileDoesNotExist) },
                                      onReady: { view in
                Task {
                    // The height arrives just after the page.
                    try? await Task.sleep(for: .milliseconds(500))
                    let result = try? await view.callAsyncJavaScript("return document.title", arguments: [:], in: nil,
                                                                     contentWorld: .defaultClient)
                    done.resume(returning: result as? String ?? "failed")
                }
            }, style: OCPageStyle(.dark, runs: runs), scrolls: false) { heights.append($0) }
            let coordinator = page.makeCoordinator()
            view.value = page.makeWebView(coordinator)
            view.coordinator = coordinator
        }
        #expect(title == (runs ? "ran" : ""))
        #expect(heights.last == 321)
    }
}

@Test func publishedSnapshotDetectsOmittedAndMetadataChanges() {
    func payload(updated: Int = 100, entry: String = "photo.png", files: OCValue = [:],
                 omitted: OCValue = ["photo.png": 120_000]) -> OCValue {
        ["info": ["entry": .string(entry), "time": ["updated": .number(Decimal(updated))]],
         "files": files, "omitted": omitted]
    }
    let initial = OCPublishedSnapshot(payload())
    #expect(initial == OCPublishedSnapshot(payload()))
    #expect(initial != OCPublishedSnapshot(payload(updated: 200)))
    #expect(initial != OCPublishedSnapshot(payload(omitted: ["photo.png": 125_000])))
    #expect(initial != OCPublishedSnapshot(payload(entry: "deck.html")))
    #expect(initial != OCPublishedSnapshot(payload(files: ["index.html": "<p>v2</p>"])))
}

private func testPicture(_ width: Int, _ height: Int, mark: CGRect? = nil) throws -> CGImage {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.04, green: 0.05, blue: 0.06, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(red: 0.6, green: 0.7, blue: 0.8, alpha: 1)
    if let mark { context.fill(mark) }
    return try #require(context.makeImage())
}

@Test func paintingIsTakenOutOfItsWrapper() throws {
    let png = NSMutableData()
    let file = try #require(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(file, try testPicture(40, 20, mark: CGRect(x: 0, y: 0, width: 10, height: 20)), nil)
    #expect(CGImageDestinationFinalize(file))
    func svg(_ box: String, _ more: String = "", mirror: String = "") -> Data {
        Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="\(box)" preserveAspectRatio="xMidYMid slice"><image width="40" height="20"\(mirror) href="data:image/png;base64,\((png as Data).base64EncodedString())"/>\(more)</svg>
        """.utf8)
    }
    let picture = try #require(OCArtifactSandbox.unwrapped(svg("3 0 34 20")))
    let source = try #require(CGImageSourceCreateWithData(picture as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == 34 && image.height == 20)
    // The light part is on the left. Mirrored, it is on the right, so a crop of the left side has none of it.
    let mirror = #" transform="matrix(-1 0 0 1 40 0)""#
    func blank(_ box: String) throws -> Bool {
        let picture = try #require(OCArtifactSandbox.unwrapped(svg(box, mirror: mirror)))
        let source = try #require(CGImageSourceCreateWithData(picture as CFData, nil))
        return OCArtifactPicture.isBlank(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    #expect(try blank("0 0 28 20"))
    #expect(try !blank("12 0 28 20"))
    // Anything that draws more than the one picture stays an SVG.
    #expect(OCArtifactSandbox.unwrapped(svg("3 0 34 20", "<path d=\"M0 0h9\"/>")) == nil)
    #expect(OCArtifactSandbox.unwrapped(svg("30 0 34 20")) == nil)
    #expect(OCArtifactSandbox.unwrapped(svg("99999999999999999999 0 34 20")) == nil)
    #expect(OCArtifactSandbox.unwrapped(Data("<svg/>".utf8)) == nil)
}

@Test func emptyPictureIsRecognized() throws {
    #expect(OCArtifactPicture.isBlank(try testPicture(840, 380)))
    #expect(!OCArtifactPicture.isBlank(try testPicture(840, 380, mark: CGRect(x: 100, y: 60, width: 200, height: 80))))
}

@Test func aFittedPreviewCanBeASolidColorButNotEmptyPaper() throws {
    func solid(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: green, blue: blue, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        return try #require(context.makeImage())
    }
    let swatch = try solid(red: 1, green: 0, blue: 0, alpha: 1)
    #expect(OCArtifactPicture.isBlank(swatch), "Existing cover retries still check for uniform snapshots.")
    #expect(!OCArtifactPicture.isBlank(swatch, acceptsSolidColor: true))
    #expect(OCArtifactPicture.isBlank(try solid(red: 1, green: 1, blue: 1, alpha: 1), acceptsSolidColor: true))
    #expect(OCArtifactPicture.isBlank(try solid(red: 0, green: 0, blue: 0, alpha: 1), acceptsSolidColor: true))
    #expect(OCArtifactPicture.isBlank(try solid(red: 1, green: 0, blue: 0, alpha: 0), acceptsSolidColor: true))
}

#if os(macOS)
@Test @MainActor func slideDeckPagePassesScrollsOnMac() {
    let slide = OCArtifactPage(path: "deck.html", html: Data(), read: { _ in Data() }, slide: 0)
    #expect(slide.makeWebView(slide.makeCoordinator()).passesScrolls)
    let page = OCArtifactPage(path: "page.html", html: Data(), read: { _ in Data() })
    #expect(!page.makeWebView(page.makeCoordinator()).passesScrolls)
    let fixed = OCArtifactPage(path: "piece.html", html: Data(), read: { _ in Data() }, scrolls: false)
    #expect(fixed.makeWebView(fixed.makeCoordinator()).passesScrolls)
}
#endif
