#if os(macOS)
import AppKit
import ApplicationServices
import SwiftUI
import Testing
import WebKit
@testable import OpenCodeKit

private let fixtureKey = "OC_DIRECT_MOCKUP_FIXTURE"

private struct MockupFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let root: String
    let author: String
    let first: String
    let second: String
    let control: String
    let firstLine: String
    let controlLine: String
    let old: String
    let revised: String
    let note: String
    let appearance: String
    let output: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[fixtureKey] != nil))
@MainActor func directStockMockupApprovalsOnMac() async throws {
    let descriptor = try #require(ProcessInfo.processInfo.environment[fixtureKey])
    let fixture = try JSONDecoder().decode(MockupFixture.self, from: Data(contentsOf: URL(fileURLWithPath: descriptor)))
    try #require((1...65535).contains(fixture.port))
    try #require(["light", "dark"].contains(fixture.appearance))
    let base = try #require(URL(string: "http://127.0.0.1:\(fixture.port)"))
    let token = try await OCAPI.redeem(fixture.pairingCode, at: base)
    let api = try OCAPI(baseURL: base, token: token)
    #expect(try await api.get("/api/info")["version"].string == "2.6.7")
    let workspace = OCWorkspace(api: api, profile: "stock-mockups-" + UUID().uuidString)
    defer { workspace.deactivate(); api.transport.retire() }
    let root = try await workspace.client.session(fixture.root)
    let author = try await workspace.client.session(fixture.author)
    workspace.sessions = [root, author]
    workspace.selected = root
    workspace.thread = OCThread(client: workspace.client, session: root, profile: workspace.profile)
    let library = OCArtifactLibrary(api: api)
    let host = try MacMockupHost(dark: fixture.appearance == "dark", output: URL(fileURLWithPath: fixture.output))
    defer { host.close() }

    func open(_ id: String, author owner: String) async throws {
        let payload = try await library.publishedContent(id)
        let place = try #require(OCMockupReview.Location(payload, artifact: id))
        try #require(place.directory == fixture.directory && place.session == owner)
        let item = try #require(OCArtifactItem(published: payload["data"]["info"], workspace: nil))
        try host.show(item, in: workspace, library: library)
    }

    let approve = "artifacts.review.approve"
    let changes = "artifacts.review.changes"
    try await open(fixture.first, author: root.id)
    try await host.page(fixture.firstLine)
    try await host.control(approve)
    try await host.capture("01-first-v1-needs-review")
    try await host.press(approve)
    try await host.returned(to: root.id)
    try await open(fixture.first, author: root.id)
    try await host.page(fixture.firstLine)
    try await host.marker("Approved · v1")
    try await host.capture("02-first-v1-approved")

    try await open(fixture.control, author: root.id)
    try await host.page(fixture.controlLine)
    try await host.control("artifacts.detail.comment")
    try #require(!host.has(approve) && !host.has(changes) && !host.has("artifacts.review.versions"))
    try await host.capture("03-ordinary-artifact")

    try await open(fixture.second, author: author.id)
    #expect(workspace.activeID == root.id, "The hosted map starts open beside the root, not its author.")
    try await host.page(fixture.old)
    try await host.control(changes)
    try await host.capture("04-map-v1-needs-review")
    try await host.press(changes)
    try await host.marker("Click a part to add a comment.")
    try await host.pinRoute(fixture.old)
    try await host.enter(fixture.note, in: "artifacts.comments.text")
    try await host.control("artifacts.comments.add")
    try await host.capture("05-map-v1-comment-editor")
    try await host.press("artifacts.comments.add")
    try await host.marker("1 comment · Click another part to add more.")
    try await host.routePinIsVisible(fixture.old)
    try await host.capture("06-map-v1-pinned-comment")
    try await host.press("artifacts.comments.send")
    try await host.returned(to: author.id)

    // Reopen the detail from the author's exact revised native artifact only
    // once its own native question is waiting, not from a simulated update.
    try await host.until("the author's v2 question", seconds: 45) {
        try await workspace.client.forms(author.id).contains {
            $0["fields"].array.first?["description"].string?.hasPrefix("Build version 2 of ") == true
        }
    }
    try await open(fixture.second, author: author.id)
    try await host.page(fixture.revised)
    try await host.marker("Build version 2 as shown?")
    try await host.control(approve)
    try await host.capture("07-map-v2-needs-review")
    try await host.press("v1")
    try await host.page(fixture.old)
    try await host.marker("Earlier version · v1")
    try #require(!host.has(approve))
    try await host.capture("08-map-compare-v1")
    try await host.press("Back to version 2")
    try await host.page(fixture.revised)
    try await host.press(approve)
    try await host.returned(to: author.id)
    try await open(fixture.second, author: author.id)
    try await host.page(fixture.revised)
    try await host.marker("Approved · v2")
    try await host.capture("09-map-v2-approved")
}

private let visitorFixtureKey = "OC_DIRECT_VISITOR_FIXTURE"

@Test(.enabled(if: ProcessInfo.processInfo.environment["OC_DIRECT_VISITOR_TABLET_HOST"] == "1"))
@MainActor func visitorReaderRevealsTheSelectedLabelInTheHostedViewport() async throws {
    let output = FileManager.default.temporaryDirectory.appending(component: "visitor-jump-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let cases: [(CGSize, CGFloat, CGFloat)] = [
        (CGSize(width: 820, height: 1180), 820, 1180),
        (CGSize(width: 1180, height: 820), 673, 820),
        (CGSize(width: 1180, height: 820), 673, 404),
        (CGSize(width: 951, height: 669), 406, 669)
    ]
    for (size, readerWidth, available) in cases {
        let host = try MacMockupHost(dark: false, output: output, size: size)
        defer { host.close() }
        let tallWrapper = available < 500 ? "#arrival {height: 1200px; display: flex; align-items: end}" : ""
        let scene = VisitorReaderProbe(html: Data("""
            <style>header {height: 1450px} footer {height: 850px} \(tallWrapper)</style>
            <main><header>Route overview</header><p id="arrival">South gate</p><footer>Route details</footer></main>
            """.utf8))
        // Compare the same page without comments at each size. The keyboard
        // case supplies the space above the docked keyboard to this Mac host.
        try host.showReaderProbe(scene, available: available, width: readerWidth, showsReview: false)
        try await host.until("the ordinary page fills the reader") {
            guard let page = try await host.readerGeometry() else { return false }
            return abs(page[0] - available) < 3 && abs(page[4] - readerWidth) < 3 && page[3] == 0
        }
        try host.showReaderProbe(scene, available: available, width: readerWidth, showsReview: true)
        try await host.until("the unselected visitor page fills the reader above its 44 point bar") {
            guard let page = try await host.readerGeometry() else { return false }
            return abs(page[0] - available + 44) < 3 && abs(page[4] - readerWidth) < 3
                && page[1] > page[0] && page[3] == 0
        }
        scene.selected = true
        var observed: [Double]?
        do {
            try await host.until("the chosen source label above the bottom bar at \(readerWidth)×\(available)", seconds: 4) {
                observed = try await host.readerGeometry()
                guard let page = observed else { return false }
                return page[1] >= 0 && page[2] <= page[0] && page[3] > 0
                    && abs(page[4] - readerWidth) < 3 && page[0] <= available - 220
            }
        } catch {
            throw OCError("Selected visitor viewport at \(readerWidth)×\(available): \(String(describing: observed)). \(error.localizedDescription)")
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["OC_DIRECT_VISITOR_TABLET_HOST"] == "1"), arguments: [false, true])
@MainActor private func visitorCardKeepsTheHostedFoldedOutReaderAndChatUsable(_ dark: Bool) async throws {
    let saved = ProcessInfo.processInfo.environment["OC_DIRECT_VISITOR_CARD_CAPTURES"]
    let output = saved.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        .appending(component: "visitor-fold-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    defer { if saved == nil { try? FileManager.default.removeItem(at: output) } }
    let host = try MacMockupHost(dark: dark, output: output, size: CGSize(width: 951, height: 669))
    defer { host.close() }
    let workspace = try visitorDictationHost()
    defer { workspace.deactivate() }
    let probe = VisitorFoldProbe()
    try host.showFoldProbe(probe, workspace: workspace)
    try await host.until("the reader is next to chat") {
        guard let page = try await host.readerGeometry() else { return false }
        return abs(page[4] - 406) < 3 && page[3] == 0 && page[1] > page[0]
    }
    try await host.press("artifacts.visitor-comments")
    try await host.press("artifacts.visitor-comments.comment.1")
    try await host.until("the selected spot is above its comment, with reader width unchanged") {
        guard let page = try await host.readerGeometry() else { return false }
        return abs(page[4] - 406) < 3 && page[3] > 0 && page[1] >= 0 && page[2] <= page[0]
    }
    try await host.visitorDockBelowPage()
    try await host.visitorPinIsVisible()
    try await host.enter("Don't change the lighthouse.", in: "fixture.chat")
    if saved != nil {
        try await host.capture("hosted-unfolded-" + (dark ? "dark" : "light"))
    }
    try await host.enter("Say whether it's an out-and-back walk.", in: "artifacts.visitor-comments.note")
    try await host.press("artifacts.visitor-comments.close")
    try await host.press("artifacts.visitor-comments")
    try await host.press("artifacts.visitor-comments.comment.1")
    #expect(probe.review.note(.comment("fixture")) == "Say whether it's an out-and-back walk.")
    #expect(probe.chat == "Don't change the lighthouse.")
    if saved != nil {
        try host.showFoldProbe(probe, workspace: workspace, fullReader: true)
        try await host.until("the selected spot is above its comment in the Mac reader") {
            guard let page = try await host.readerGeometry() else { return false }
            return abs(page[4] - 951) < 3 && page[3] > 0 && page[1] >= 0 && page[2] <= page[0]
        }
        try await host.visitorDockBelowPage()
        try await host.capture("mac-" + (dark ? "dark" : "light"))
    }
}

@MainActor @Observable private final class VisitorFoldProbe {
    let review = OCVisitorReview()
    var chat = ""
    var open = false

    let html = Data("""
        <!doctype html><html><head><meta name="viewport" content="width=device-width">
        <style>:root{color-scheme:light dark}body{margin:0;background:#fff9eb;color:#183f3e}
        @media(prefers-color-scheme:dark){body{background:#132c2e;color:#faf1de}}
        header{height:1450px;display:flex;align-items:flex-end}
        header div{height:142px;width:100%;background:linear-gradient(165deg,#ceddba 34%,#89aea6 35%,#2a6557 70%,#bb8756 71%,#2a6557 87%)}
        article{max-width:600px;margin:auto;padding:22px}h1{font:700 44px Georgia;margin:0}
        p{font:18px/1.5 Georgia;margin:8px 0}footer{height:700px}</style></head>
        <body><header aria-label="Illustrated coastline"><div></div></header><article><h1>Lark Bay</h1>
        <p><span id="arrival">55 min</span></p><hr><h2>From the village</h2>
        <p>Start at the stone steps by the harbor. Follow the low wall and take the path through the dunes.</p>
        <footer></footer></article></body></html>
        """.utf8)
}

private struct VisitorFoldProbeView: View {
    @Bindable var scene: VisitorFoldProbe
    let workspace: OCWorkspace
    let fullReader: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            if !fullReader {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Unbound").font(.headline)
                    Text("Turn my notes on Lark Bay into a short guide for a Sunday walk.")
                    Text("The walking guide is ready. I put the distance and walking time at the top.").foregroundStyle(palette.muted)
                    Spacer()
                    TextField("Message Unbound", text: $scene.chat).accessibilityIdentifier("fixture.chat")
                }
                .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Divider()
            }
            reader.frame(width: fullReader ? 951 : OCSidePane.readerWidth(0, in: 867, sideStatus: true, tablet: false))
            if !fullReader {
                Text("9:41").font(.headline).frame(width: 84, alignment: .center)
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 22)
            }
        }
        .background(palette.background)
    }

    private var reader: some View {
        let picked = scene.review.detail != nil
        let anchor = OCVisitorComment.Anchor(x: 0.6, y: 0.7, width: 393, height: 852, label: "55 min",
                                             path: "1/1/1/0:span", dx: 0.5, dy: 0.5, signature: "f24deb97d24ab7fb")
        let paint = OCVisitorCardPaint(scheme)
        let marks = OCPageMarks(picking: false, marks: [], line: Color.ocMark(scheme).ocHex,
                                ink: Color.ocMarkInk(scheme).ocHex,
                                visitors: [.init(key: "fixture", path: "index.html", number: 1, name: "Mira",
                                                 label: "Guest comment 1 from Mira", nearby: "55 min", chosen: picked,
                                                 anchor: anchor)],
                                visitorSurface: paint.surface.ocHex, visitorInk: paint.ink.ocHex)
        let comment = OCVisitorComment(id: "1", publicationID: "art_fixture", version: 2, release: nil, entry: "index.html",
                                       author: "Mira Lane", text: "Is that 55 minutes one way or round trip?",
                                       createdAt: "2026-12-31T09:38:00Z",
                                       anchor: anchor)
        let row = OCVisitorReviewRow(id: "fixture", number: 1, namespace: .publicLinks, comment: comment, verifiedEmail: nil,
                                     done: false, earlier: false, canSetState: true, pinLocated: true)
        return VStack(spacing: 0) {
            Text("Lark Bay").font(.headline).frame(maxWidth: .infinity, minHeight: 51, alignment: .leading)
                .padding(.horizontal, 16)
            Divider()
            OCArtifactPage(path: "index.html", html: scene.html, read: { _ in Data() }, marks: marks)
                .modifier(OCVisitorReaderDock {
                    if scene.open {
                        OCVisitorReviewPanel(review: scene.review, workspace: workspace, directory: "/fixture",
                            dictationKey: .init(profile: workspace.profile, artifact: "fixture"), rows: [row],
                            loading: false, available: true, canLoadMore: false, failed: false, problem: nil, sending: false,
                            moving: nil, close: { scene.open = false; scene.review.showList() }, retry: {}, loadMore: {},
                            toggleAll: { scene.review.toggleAll([row.id]) }, open: { scene.review.open($0.id, done: $0.done) },
                            setDone: { _ in }, send: { _, _ in })
                    } else {
                        Button("Visitor comments") { scene.open = true }
                            .frame(height: 44).accessibilityIdentifier("artifacts.visitor-comments")
                    }
                } floating: { scene.open } typing: { false } paper: { scheme == .dark ? 0x132C2E : 0xFFF9EB })
        }.foregroundStyle(paint.ink)
    }
}

@Test func tabletReaderDistinguishesTheDockedKeyboardFromAHiddenKeyboard() {
    let window = CGRect(x: 0, y: 0, width: 1180, height: 820)
    #expect(!OCArtifactKeyboardGeometry.coversSafeContent(.zero, in: window, bottomInset: 20))
    #expect(!OCArtifactKeyboardGeometry.coversSafeContent(CGRect(x: 0, y: 800, width: 1180, height: 20),
                                                         in: window, bottomInset: 20))
    #expect(OCArtifactKeyboardGeometry.coversSafeContent(CGRect(x: 0, y: 404, width: 1180, height: 416),
                                                        in: window, bottomInset: 20))
}

@MainActor @Observable private final class VisitorReaderProbe {
    let html: Data
    var selected = false
    init(html: Data) { self.html = html }
}

private struct VisitorReaderProbeView: View {
    let scene: VisitorReaderProbe
    let showsReview: Bool

    var body: some View {
        let visitor = OCPageMarks.Visitor(key: "guest", path: "index.html", number: 1, name: "Guest",
                                          label: "Guest comment 1 from Guest", nearby: "South gate", chosen: scene.selected)
        let marks = OCPageMarks(picking: false, marks: [], line: "#224466", ink: "#FFFFFF", visitors: [visitor])
        OCArtifactPage(path: "index.html", html: scene.html, read: { _ in Data() },
                       marks: showsReview ? marks : nil)
            .modifier(OCVisitorReaderDock {
                if showsReview { Text("Visitor comments").frame(height: scene.selected ? 220 : 44) }
            } floating: { scene.selected } typing: { false } paper: { nil })
    }
}

private struct VisitorBadgePage: View {
    let html: Data
    let visitor: OCPageMarks.Visitor

    var body: some View {
        let marks = OCPageMarks(picking: false, marks: [], line: "#b4552f", ink: "#FFFFFF",
                                visitors: [visitor], visitorSurface: "#FFFFFF", visitorInk: "#1A1A18")
        OCArtifactPage(path: "index.html", html: html, read: { _ in Data() }, marks: marks)
    }
}

@MainActor
private func visitorDictationHost() throws -> OCWorkspace {
    let url = try #require(URL(string: "http://127.0.0.1:1"))
    let workspace = try OCWorkspace(api: OCAPI(baseURL: url, token: "visitor-layout-fixture"),
                                    profile: "visitor-layout-\(UUID())")
    workspace.isOnline = true
    return workspace
}

@Test
@MainActor func visitorPinBadgeKeepsPageWordsClear() async throws {
    let style = """
    <style>html,body{margin:0;padding:0;background:#fff9eb}article{max-width:600px;margin:auto;padding:18px 25px}p{font:18px/1.5 Georgia;margin:8px 0}h1{font:700 40px Georgia;margin:7px 0 10px}</style>
    """
    let long = String(repeating: "The walking path follows the low wall and turns through the dunes beside the harbor. ", count: 4)
    let more = String(repeating: " More words continue along the headland and back down toward the stone steps by the water. ", count: 3)
    let cases: [(name: String, size: CGSize, html: String, nearby: String, scope: String, heading: String, afterLine: Bool)] = [
        ("middle of a line", CGSize(width: 406, height: 300),
         style + #"<article><p id="p">2.4 mi · <span>55 min</span> · Easy</p></article>"#,
         "55 min", "#p", "", true),
        ("right edge", CGSize(width: 320, height: 240),
         style + #"<style>#p{width:280px;margin:60px 0 0;white-space:nowrap}</style><p id="p">Words before <span>right edge target</span> words after</p>"#,
         "right edge target", "#p", "", false),
        ("long wrapped paragraph", CGSize(width: 406, height: 620),
         style + "<article><h1>Coastal guide</h1><p id=\"p\">\(long)<span>the chosen stop</span>\(more)</p><div style=\"height:80px\"></div></article>",
         "the chosen stop", "#p", "h1", false)
    ]
    for item in cases {
        let output = FileManager.default.temporaryDirectory.appending(component: "badge-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let host = try MacMockupHost(dark: false, output: output,
                                     size: NSSize(width: item.size.width, height: item.size.height))
        defer { host.close() }
        let visitor = OCPageMarks.Visitor(key: "fixture", path: "index.html", number: 2, name: "Mira",
                                          label: "Guest comment 2 from Mira", nearby: item.nearby, chosen: true)
        try host.showBadgePage(html: item.html, visitor: visitor, size: item.size)
        var parsed: [String: Any]?
        try await host.until("a clear visitor badge for \(item.name)") {
            guard let report = try await host.badgeReport(scope: item.scope, heading: item.heading),
                  let data = report.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["box"] is [String: Any] else { return false }
            parsed = object
            return true
        }
        let report = try #require(parsed)
        #expect((report["covered"] as? [Any])?.isEmpty == true,
                "The badge covered words at \(item.name): \(report)")
        let box = try #require(report["box"] as? [String: Any])
        let left = (box["left"] as? NSNumber)?.doubleValue ?? -1
        let right = (box["right"] as? NSNumber)?.doubleValue ?? -1
        let top = (box["top"] as? NSNumber)?.doubleValue ?? -1
        let bottom = (box["bottom"] as? NSNumber)?.doubleValue ?? -1
        let width = (box["innerWidth"] as? NSNumber)?.doubleValue ?? 0
        let height = (box["innerHeight"] as? NSNumber)?.doubleValue ?? 0
        #expect(left >= 0 && right <= width && top >= 0 && bottom <= height,
                "The badge left the viewport at \(item.name): \(box)")
        if item.afterLine {
            let lineRight = (report["lineRight"] as? NSNumber)?.doubleValue ?? .infinity
            #expect(left >= lineRight, "The badge should sit after the last word at \(item.name): \(report)")
        }
    }
    let output = FileManager.default.temporaryDirectory.appending(component: "badge-offscreen-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let size = CGSize(width: 406, height: 300)
    let host = try MacMockupHost(dark: false, output: output, size: NSSize(width: size.width, height: size.height))
    defer { host.close() }
    let visitor = OCPageMarks.Visitor(key: "far", path: "index.html", number: 3, name: "Mira",
                                      label: "Guest comment 3 from Mira", nearby: "Farther down the page", chosen: false)
    try host.showBadgePage(html: style + "<div style=\"height:1200px\"></div><p id=\"far\">Farther down the page</p>",
                           visitor: visitor, size: size)
    var onScreen: Bool?
    try await host.until("the offscreen legacy pin has drawn") {
        let value = try await host.visitorBadgeOnScreen()
        if let value { onScreen = value; return true }
        return false
    }
    #expect(onScreen == false, "An offscreen legacy badge must stay offscreen rather than cover visible content.")
}

private struct VisitorCoverReader: View {
    @Environment(\.ocArtifactCommentCovered) private var covered

    var body: some View {
        Text(covered ? "Owner editor covered" : "Owner editor clear")
    }
}

@Test
@MainActor func visitorPanelCoversTheOwnerCommentEditor() async throws {
    let output = FileManager.default.temporaryDirectory.appending(component: "visitor-cover-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let workspace = try visitorDictationHost()
    defer { workspace.deactivate() }
    let item = try #require(OCArtifactItem(published: ["id": "art_local", "entry": "index.html", "title": "Page",
                                                     "sessionID": "ses_verified"], workspace: nil))
    let session = OCVisitorReviewSession()
    session.showing = true
    let host = try MacMockupHost(dark: false, output: output, size: NSSize(width: 390, height: 600))
    defer { host.close() }
    try host.showCoverProbe(workspace: workspace, item: item, session: session)
    try await host.until("the open visitor panel covers the owner editor") { host.has("Owner editor covered") }
    session.showing = false
    try await host.until("the owner editor returns when the visitor panel closes") { host.has("Owner editor clear") }
}

@Test
@MainActor func groupSendIncludesOnlyVisibleSelectedCommentsWhileMoreLoad() async throws {
    let output = FileManager.default.temporaryDirectory.appending(component: "visitor-pending-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let host = try MacMockupHost(dark: false, output: output, size: NSSize(width: 920, height: 720))
    defer { host.close() }
    let review = OCVisitorReview()
    let comment = OCVisitorComment(id: "1", publicationID: "art_pending", version: nil, release: nil, entry: nil,
                                   author: "Guest", text: "Please mark the entrance.", createdAt: "2026-12-29T12:00:00Z",
                                   anchor: nil)
    let row = OCVisitorReviewRow(id: "visible", number: 1, namespace: .publicLinks, comment: comment,
                                 verifiedEmail: nil, done: false, earlier: false, canSetState: true)
    review.toggle("visible")
    review.toggle("unloaded")
    var sent: [String] = []
    let workspace = try visitorDictationHost()
    defer { workspace.deactivate() }
    try host.showTabletPanel(OCVisitorReviewPanel(
        review: review, workspace: workspace, directory: "/fixture",
        dictationKey: .init(profile: workspace.profile, artifact: "visitor-layout"), rows: [row],
        loading: true, available: true, canLoadMore: true, failed: false, problem: nil,
        sending: false, moving: nil, close: {}, retry: {}, loadMore: {}, toggleAll: {}, open: { _ in },
        setDone: { _ in }, send: { rows, _ in sent = rows.map(\.id) }))
    try await host.marker("artifacts.visitor-comments.selection-pending")
    try await host.press("artifacts.visitor-comments.send")
    #expect(sent == ["visible"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["OC_DIRECT_VISITOR_TABLET_HOST"] == "1"))
@MainActor func visitorSelectMoreFromTheHostedTabletPanel() async throws {
    let size = NSSize(width: 1180, height: 820)
    let output = FileManager.default.temporaryDirectory.appending(component: "visitor-tablet-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let host = try MacMockupHost(dark: false, output: output, size: size)
    defer { host.close() }
    let review = OCVisitorReview()
    let comment = OCVisitorComment(id: "2", publicationID: "art_coast", version: nil, release: nil, entry: nil,
                                   author: "Guest", text: "Which entrance should we meet at?", createdAt: "2026-12-29T12:00:00Z",
                                   anchor: .init(x: 0.5, y: 0.5, width: 390, height: 844, label: "Unmatched path"))
    let row = OCVisitorReviewRow(id: "guest", number: 2, namespace: .publicLinks, comment: comment, verifiedEmail: nil,
                                 done: false, earlier: false, canSetState: true, pinMissing: true)
    review.open(row.id, done: false)
    let workspace = try visitorDictationHost()
    try host.showTabletPanel(OCVisitorReviewPanel(
        review: review, workspace: workspace, directory: "/fixture",
        dictationKey: .init(profile: workspace.profile, artifact: "visitor-layout"), rows: [row], loading: false, available: true, canLoadMore: false, failed: false, problem: nil,
        sending: false, moving: nil, close: {}, retry: {}, loadMore: {}, toggleAll: {}, open: { _ in },
        setDone: { _ in }, send: { _, _ in }))
    try await host.marker("Pinned on the shared page. Location unavailable.")
    try await host.press("artifacts.visitor-comments.identity")
    try await host.marker("This name hasn’t been verified.")
    try await host.press("Close details")
    try await host.press("artifacts.visitor-comments.actions")
    try await host.press("artifacts.visitor-comments.select-more")
    try await host.until("a return to the selected visitor list") {
        review.detail == nil && review.selected == [row.id]
    }
    try await host.marker("Pin location unavailable")
    try await host.marker("Send to chat")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["OC_DIRECT_VISITOR_TABLET_HOST"] == "1"))
@MainActor func visitorSelectionLeavesRoomForCommentsAboveTheHostedKeyboard() async throws {
    let output = FileManager.default.temporaryDirectory.appending(component: "visitor-selection-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: output) }
    let host = try MacMockupHost(dark: false, output: output, size: NSSize(width: 1180, height: 820))
    defer { host.close() }
    let review = OCVisitorReview()
    let rows = (1...2).map { index in
        let comment = OCVisitorComment(id: String(index), publicationID: "art_route", version: nil, release: nil,
                                       entry: nil, author: "Guest", text: "Please label the meeting place.",
                                       createdAt: "2026-12-29T12:00:00Z", anchor: nil)
        return OCVisitorReviewRow(id: String(index), number: index, namespace: .publicLinks, comment: comment,
                                  verifiedEmail: nil, done: false, earlier: false, canSetState: true)
    }
    for row in rows { review.toggle(row.id) }
    var sent: [String] = []
    let workspace = try visitorDictationHost()
    try host.showTabletPanel(OCVisitorReviewPanel(
        review: review, workspace: workspace, directory: "/fixture",
        dictationKey: .init(profile: workspace.profile, artifact: "visitor-layout"), rows: rows, loading: false, available: true, canLoadMore: false, failed: false, problem: nil,
        sending: false, moving: nil, close: {}, retry: {}, loadMore: {}, toggleAll: {}, open: { _ in },
        setDone: { _ in }, send: { rows, _ in sent = rows.map(\.id) }), available: 317)
    try await host.enter("Use the confirmed entrance.", in: "artifacts.visitor-comments.note")
    try await host.checkCompactVisitorSelection()
    try await host.press("artifacts.visitor-comments.send")
    #expect(review.selectionNote == "Use the confirmed entrance." && sent == ["1", "2"])
}

@Test(arguments: ["deleted", "edited"])
@MainActor func visitorDictationFinishesButDoesNotQuoteADeletedOrEditedComment(_ change: String) async throws {
    let client = try VisitorRPC.client(mode: "fresh-dictation-" + change)
    let workspace = OCWorkspace(api: client.api, profile: "visitor-dictation-" + UUID().uuidString)
    workspace.isOnline = true
    let root = try await workspace.client.session("ses_verified")
    workspace.sessions = [root]
    let item = try #require(OCArtifactItem(published: ["id": "art_local", "entry": "index.html", "title": "Page",
                                                     "sessionID": "ses_verified"], workspace: nil))
    let review = OCVisitorReview()
    let key = OCVisitorReview.DictationKey(profile: workspace.profile, artifact: item.pinID)
    review.retainDictation(key)
    let draftPath = OCDraftFile.path(profile: workspace.profile, id: root.id)
    let output = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer {
        workspace.deactivate()
        client.api.transport.retire()
        OCUnsent.keep(nil as OCVisitorReview?, for: key)
        _ = VisitorRPC.dictationRequests(for: client, clear: true)
        try? FileManager.default.removeItem(at: draftPath)
        try? FileManager.default.removeItem(at: output)
    }

    let row = [OCVisitorScope.Namespace.publicLinks.rawValue, "art_public", VisitorRPC.release, "1"]
        .map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    let target = OCVisitorReview.NoteTarget.comment(row)
    let recorder = StubDictationRecorder()
    let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
    let destination = review.dictationDestination(target, dictation: dictation)
    let host = try MacMockupHost(dark: false, output: output, size: NSSize(width: 1_180, height: 820))
    defer { host.close() }
    try host.showVisitorReader(item, in: workspace)
    try await host.press("artifacts.visitor-comments")
    try await host.press("artifacts.visitor-comments.comment.1")
    try #require(review.noteTarget == target)

    // Use the real note destination, delayed Send button and artifact handoff. Only audio and RPC data are fixtures.
    review.editNote("Please", in: target)
    dictation.recording.start(scope: .init(server: client.api.scopeID, directory: client.scope.directory, context: "visitor-fixture"),
                              to: destination, resolve: { OCModelReference(providerID: "fixture", modelID: "fixture") },
                              transcribe: { _, _ in "keep my review note" })
    await dictation.recording.control.operation?.value
    try #require(dictation.recording.listening)
    workspace.dictatingEditor(dictation.recording, onSettled: { review.releaseDictation(key) })

    try await host.press("artifacts.visitor-comments.send")
    #expect(recorder.stops == 1)
    #expect(VisitorRPC.dictationRequests(for: client).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: draftPath.path))
    let finished = try #require(recorder.completion)
    finished(.success(.init(pcm: OCDictationTestAudio.speech())))
    await dictation.recording.settled()

    let notice = change == "deleted" ? "A visitor deleted this comment. It wasn’t sent."
        : "A visitor comment changed. Review it before sending it to chat."
    try await host.until("a refused quote or an unexpected chat draft") {
        host.has(notice) || FileManager.default.fileExists(atPath: draftPath.path)
    }
    #expect(host.has(notice))
    #expect(VisitorRPC.dictationRequests(for: client) == ["readVisitorComment"])
    #expect(!FileManager.default.fileExists(atPath: draftPath.path))
    #expect(workspace.activeID == nil)
    #expect(OCUnsent.value(key, as: OCVisitorReview.self)?.note(target) == "Please keep my review note")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["OC_DIRECT_QUESTION_RETRY_HOST"] == "1"),
      arguments: ["Try again", "opencode.form.dictation", "blocked"])
@MainActor func questionMicrophoneRetriesIntoItsOriginalField(_ action: String) async throws {
    let output = FileManager.default.temporaryDirectory.appending(component: "question-retry-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    defer {
        if let diagnostics = try? String(contentsOf: output.appendingPathComponent("failure.ax.txt"), encoding: .utf8) {
            print(diagnostics)
        }
        try? FileManager.default.removeItem(at: output)
    }
    let host = try MacMockupHost(dark: false, output: output)
    defer { host.close() }
    let workspace = try visitorDictationHost()
    let raw: OCValue = [
        "id": "fixture-question", "sessionID": "fixture-chat", "metadata": ["kind": "question", "tool": ["id": "fixture"]],
        "fields": [["key": "answer", "type": "string"], ["key": "other", "type": "string"]],
    ]
    let fields = OCFormData(raw: raw).fields
    let field = try #require(fields.first)
    let otherField = try #require(fields.last)
    let recorder = StubDictationRecorder()
    let target = OCDecisionTarget(api: workspace.api, sessionID: "fixture-chat", item: raw)
    let question = OCQuestionAnswerDraft.open(target: target, raw: raw,
                                              makeDictation: { OCDictation(control: .init(recorder: recorder)) })
    let draft = try #require(question)
    defer { draft.finish(); workspace.deactivate() }
    draft.answers.strings[field.key] = "Call"
    draft.answers.strings[otherField.key] = "Leave alone"
    let destination = try #require(draft.destination(for: field))
    let model = OCModelReference(providerID: "fixture", modelID: "fixture")
    @MainActor final class Transcription {
        var available = false
    }
    let transcription = Transcription()
    let hold = AsyncStream<Void>.makeStream()
    defer { hold.continuation.finish() }
    let dictation = draft.dictation
    dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination, resolve: { model },
                    transcribe: { _, _ in
        guard transcription.available else { throw OCTranscriptionError.modelUnavailable }
        for await _ in hold.stream {}
        return "Dana"
    })
    try #require(draft.started(in: field))
    workspace.dictatingEditor(dictation)
    await dictation.control.operation?.value
    dictation.control.stop()
    let complete = try #require(recorder.completion)
    complete(.success(.init(pcm: OCDictationTestAudio.speech())))
    await dictation.settled()
    try #require(dictation.control.canRetry && dictation.issue != nil)
    transcription.available = true

    let other = OCDictation(control: .init(recorder: StubDictationRecorder()))
    defer { other.cancel() }
    if action == "blocked" {
        other.start(scope: draft.scope(for: otherField, directory: "/fixture"),
                    to: try #require(draft.destination(for: otherField)), resolve: { model },
                    transcribe: { _, _ in "unexpected" })
        await other.control.operation?.value
        workspace.dictatingEditor(other)
        try #require(other.listening)
    }
    let mic = OCQuestionMicrophone(workspace: workspace, directory: "/fixture", visible: true,
                                   draft: draft, field: field, destination: destination)
    if action == "Try again" {
        // Exercise the button installed in the alert without presenting a system alert on the Studio.
        try host.showDictationControl(mic.button(available: { true }, editor: UUID()).retryButton { .active })
    } else {
        dictation.dismissIssue()
        try host.showDictationControl(mic)
    }
    if action == "blocked" {
        try await host.checkDisabled("opencode.form.dictation")
        #expect(dictation.control.canRetry && other.listening)
        #expect(draft.answers.strings[field.key] == "Call")
        return
    }
    try await host.press(action)
    #expect(dictation.busy, "The retry action should start transcribing the kept recording.")
    #expect(!workspace.canDictateEditor(other), "A retry must register the question's dictation before other editors can start.")
    hold.continuation.finish()
    await dictation.settled()
    #expect(draft.answers.strings[field.key] == "Call Dana")
    #expect(draft.answers.strings[otherField.key] == "Leave alone")
    #expect(!dictation.control.canRetry)
}

private struct VisitorFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let artifact: String
    let main: String
    let publisher: String
    let control: String
    let appearance: String
    let output: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[visitorFixtureKey] != nil))
@MainActor func directStockVisitorReviewOnMac() async throws {
    let descriptor = try #require(ProcessInfo.processInfo.environment[visitorFixtureKey])
    let fixture = try JSONDecoder().decode(VisitorFixture.self, from: Data(contentsOf: URL(fileURLWithPath: descriptor)))
    try #require((1...65535).contains(fixture.port) && ["light", "dark"].contains(fixture.appearance))
    let base = try #require(URL(string: "http://127.0.0.1:\(fixture.port)"))
    let token = try await OCAPI.redeem(fixture.pairingCode, at: base)
    let api = try OCAPI(baseURL: base, token: token)
    #expect(try await api.get("/api/info")["version"].string == "2.6.7")
    let workspace = OCWorkspace(api: api, profile: "stock-visitors-" + UUID().uuidString)
    defer { workspace.deactivate(); api.transport.retire() }
    let control = try await workspace.client.session(fixture.control)
    let main = try await workspace.client.session(fixture.main)
    let publisher = try await workspace.client.session(fixture.publisher)
    try #require(Set([main.id, publisher.id, control.id]).count == 3)
    try #require(main.parentID == nil && publisher.parentID == main.id && control.parentID == nil)
    workspace.isOnline = true
    workspace.sessions = [control, main, publisher]
    workspace.selected = control
    workspace.thread = OCThread(client: workspace.client, session: control, profile: workspace.profile)
    let library = OCArtifactLibrary(api: api)
    let payload = try await library.publishedContent(fixture.artifact)
    let item = try #require(OCArtifactItem(published: payload["data"]["info"], workspace: nil))
    try #require(payload["location"]["directory"].string == fixture.directory)
    try #require(payload["data"]["info"]["sessionID"].string == publisher.id)
    let publics = try #require(await OCVisitorCommentsAPI.forArtifact(item, library: library))
    let invited = publics.scoped(to: .namedLinks)
    let named = try #require(try await invited.list(after: nil)?.comments.first { $0.nearbyLabel == "Lighthouse illustration" })
    let open = try #require(try await publics.list(after: nil))
    let publicRow = try #require(open.comments.first { $0.nearbyLabel == "West Beach" })
    let namedDate = try #require(named.date)
    let publicDate = try #require(publicRow.date)
    try #require(namedDate != publicDate)
    try #require(open.comments.filter { $0.id != publicRow.id }.allSatisfy { ($0.date ?? .distantPast) < min(namedDate, publicDate) })
    try #require(try await publics.resolveDestination(for: publicRow) == main.id)
    try #require(try await invited.resolveDestination(for: named) == main.id)

    let host = try MacMockupHost(dark: fixture.appearance == "dark", output: URL(fileURLWithPath: fixture.output))
    defer { host.close() }
    try host.show(item, in: workspace, library: library, visitorReview: true)
    try await host.visitorPins(at: ["Lighthouse illustration", "West Beach"])
    try await host.visitorBarBelowPage()
    try await host.capture("01-visitor-comments-and-guest-pins")
    try await host.press("artifacts.visitor-comments")
    let first = "artifacts.visitor-comments.comment.1", second = "artifacts.visitor-comments.comment.2"
    let namedID = namedDate > publicDate ? first : second
    try await host.press(namedID)
    try await host.marker(try #require(named.verifiedEmail) + " · Email verified")
    try await host.capture("02-named-visitor-detail")
    try await host.press("artifacts.visitor-comments.actions")
    try await host.press("Mark as done")
    try await host.until("verified server Done state") {
        try await invited.list(after: nil)?.comments.first { $0.id == named.id }?.effectiveState == .done
    }
    try await host.capture("03-comment-marked-done")
    try await host.press(namedID)
    try await host.press("artifacts.visitor-comments.actions")
    try await host.press("Reopen")
    try await host.until("verified server Reopen") {
        try await invited.list(after: nil)?.comments.first { $0.id == named.id }?.effectiveState == .open
    }
    try await host.press(namedDate > publicDate ? second : first)
    try await host.marker("artifacts.visitor-comments.identity")
    try await host.capture("04-public-visitor-detail")
    try await host.press("artifacts.visitor-comments.actions")
    try await host.press("artifacts.visitor-comments.select-more")
    try await host.press("Select all")
    let note = "Please make a shortlist."
    try await host.enter(note, in: "artifacts.visitor-comments.note")
    try await host.capture("05-visitor-selection-and-owner-note")

    func history(_ chat: OCSession) async throws -> [OCValue] {
        try await api.get("/api/session/\(chat.id)/message", query: OCAPI.location(fixture.directory))["data"].array
    }
    let oldMain = try await history(main), oldPublisher = try await history(publisher), oldControl = try await history(control)
    try await host.press("artifacts.visitor-comments.send")
    try await host.returned(to: main.id)
    #expect(try await history(main) == oldMain)
    #expect(try await history(publisher) == oldPublisher)
    #expect(try await history(control) == oldControl)
    let thread = try #require(workspace.thread)
    let batch = try #require(thread.composer.visitorFeedback)
    #expect(thread.composer.text == note)
    #expect(batch.quotes.contains { $0.comment.id == named.id && $0.emailVerified })
    #expect(batch.quotes.contains { $0.comment.id == publicRow.id && !$0.emailVerified })
    thread.connected = true
    try #require(await thread.submit())
    try await host.until("one native visitor review in the project's main chat") {
        try await history(main).filter { OCMessage.metadata($0)[OCVisitorFeedbackBatch.key] != .null }.count == 1
    }
    let sent = try #require(try await history(main).first { OCMessage.metadata($0)[OCVisitorFeedbackBatch.key] != .null })
    let savedText = try #require(sent["text"].string)
    let card = try #require(OCVisitorFeedbackBatch.read(sent, text: savedText))
    #expect(card.note == note)
    #expect(card.quotes.map(\.text) == batch.quotes.map(\.text))
    try host.captureVisitorQuote(card)
    #expect(try await history(publisher) == oldPublisher)
    #expect(try await history(control) == oldControl)
    #expect(try await library.publishedContent(fixture.artifact)["data"] == payload["data"])
}

/// A process-local host like the native Settings capture fixture. Never
/// orders a key window, starts the app runtime, posts an event or uses Keychain.
@MainActor private final class MacMockupHost {
    private let window: NSWindow
    private var host: NSHostingView<AnyView>
    private let size: NSSize
    private let dark: Bool
    private let output: URL
    private let defaultsName: String
    private let defaults: UserDefaults
    private var primed = false
    private var returnSession: String?

    init(dark: Bool, output: URL, size: NSSize = NSSize(width: 920, height: 720)) throws {
        self.dark = dark
        self.output = output
        self.size = size
        let name = "org.unbound.mockup-fixture." + UUID().uuidString
        defaultsName = name
        defaults = try #require(UserDefaults(suiteName: name))
        host = NSHostingView(rootView: AnyView(EmptyView()))
        // Cache the live SwiftUI controls even while the window is off-display.
        host.wantsLayer = true
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                          backing: .buffered, defer: false)
        let app = NSApplication.shared
        try #require(!app.isActive)
        if app.activationPolicy() != .accessory {
            try #require(app.setActivationPolicy(.accessory))
            app.finishLaunching()
        }
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull, "The fixture needs display geometry to place its off-display window.")
        window.setFrameOrigin(NSPoint(x: bounds.maxX + 4096, y: bounds.maxY + 4096))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        try isolated()
    }

    func close() {
        window.contentView = nil
        window.close()
        defaults.removePersistentDomain(forName: defaultsName)
    }

    func show(_ item: OCArtifactItem, in workspace: OCWorkspace, library: OCArtifactLibrary,
              visitorReview: Bool = false) throws {
        returnSession = nil
        let dismiss: () -> Void = { [weak self] in self?.host.rootView = AnyView(EmptyView()) }
        let actions = OCArtifactActions(workspace: workspace, item: item, arrive: {}, reviewArrived: { [weak self] in
            self?.returnSession = workspace.activeID
            dismiss()
        })
        let scheme: ColorScheme = dark ? .dark : .light
        let palette = DuetPalette.resolved(for: scheme, theme: .unbound)
        let detail = OCArtifactDetail(library: library, item: item, actions: actions, pane: OCArtifactPane(close: dismiss))
        let reader = visitorReview ? AnyView(detail.modifier(OCVisitorFeedback(workspace: workspace, item: item) { [weak self] in
            self?.returnSession = workspace.activeID
            dismiss()
        })) : AnyView(detail)
        let content = AnyView(
            reader
                .id(UUID())
                .defaultAppStorage(defaults)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.scenePhase, .active)
                .frame(width: size.width, height: size.height)
                .background(palette.background)
        )
        try mount(content)
    }

    func showVisitorReader(_ item: OCArtifactItem, in workspace: OCWorkspace) throws {
        let palette = DuetPalette.resolved(for: .light, theme: .unbound)
        try mount(AnyView(Color.clear
            .modifier(OCVisitorFeedback(workspace: workspace, item: item, showChat: {}))
            .defaultAppStorage(defaults)
            .environment(\.duetPalette, palette)
            .environment(\.colorScheme, .light)
            .environment(\.scenePhase, .active)
            .frame(width: size.width, height: size.height)))
    }

    func showBadgePage(html: String, visitor: OCPageMarks.Visitor, size: CGSize) throws {
        try mount(AnyView(VisitorBadgePage(html: Data(html.utf8), visitor: visitor)
            .frame(width: size.width, height: size.height)))
    }

    func showCoverProbe(workspace: OCWorkspace, item: OCArtifactItem,
                        session: OCVisitorReviewSession) throws {
        let palette = DuetPalette.resolved(for: .light, theme: .unbound)
        try mount(AnyView(VisitorCoverReader()
            .modifier(OCVisitorFeedback(workspace: workspace, item: item, showChat: {}, sharedSession: session))
            .defaultAppStorage(defaults)
            .environment(\.duetPalette, palette)
            .environment(\.colorScheme, .light)
            .environment(\.scenePhase, .active)
            .frame(width: 390, height: 600)))
    }

    func visitorBadgeOnScreen() async throws -> Bool? {
        guard let view = web else { return nil }
        let value = try await view.callAsyncJavaScript("""
            const overlay = document.querySelector('unbound-marks');
            if (!overlay) return null;
            for (let y = 2; y < innerHeight; y += 4)
                for (let x = 2; x < innerWidth; x += 4)
                    if (document.elementFromPoint(x, y) === overlay) return true;
            return false;
            """, arguments: [:], in: nil, contentWorld: .page)
        return value as? Bool
    }

    func badgeReport(scope: String, heading: String = "") async throws -> String? {
        guard let view = web else { return nil }
        return try? await view.callAsyncJavaScript("""
            const overlay = document.querySelector('unbound-marks');
            if (!overlay) return null;
            const hitOverlay = (x, y) => {
                const hit = document.elementFromPoint(x, y);
                return hit === overlay || hit?.closest?.('unbound-marks') === overlay;
            };
            const linesOf = (selector) => {
                const scope = document.querySelector(selector);
                if (!scope) return [];
                const range = document.createRange();
                range.selectNodeContents(scope);
                return [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
            };
            const lines = [...linesOf(scope), ...(heading ? linesOf(heading) : [])];
            let box = null;
            for (let y = 2; y < innerHeight && !box; y += 4) {
                for (let x = 2; x < innerWidth; x += 4) {
                    if (!hitOverlay(x, y)) continue;
                    let left = x, right = x, top = y, bottom = y;
                    while (left > 0 && hitOverlay(left - 1, y)) left--;
                    while (right < innerWidth - 1 && hitOverlay(right + 1, y)) right++;
                    const midX = Math.round((left + right) / 2);
                    while (top > 0 && hitOverlay(midX, top - 1)) top--;
                    while (bottom < innerHeight - 1 && hitOverlay(midX, bottom + 1)) bottom++;
                    box = { left, right: right + 1, top, bottom: bottom + 1, innerWidth, innerHeight };
                    break;
                }
            }
            if (!box) return null;
            const covered = [];
            for (const r of lines) {
                const ys = [r.top + 2, r.top + r.height / 2, r.bottom - 2];
                let found = false;
                for (let x = r.left + 1; x < r.right && !found; x += 2)
                    for (const y of ys)
                        if (hitOverlay(x, y)) { covered.push([x, y]); found = true; break; }
            }
            const lineRight = lines.length ? Math.max(...lines.map(r => r.right)) : 0;
            return JSON.stringify({ covered, box, lineRight, lines: lines.length });
            """, arguments: ["scope": scope, "heading": heading], in: nil, contentWorld: .page) as? String
    }

    func showFoldProbe(_ probe: VisitorFoldProbe, workspace: OCWorkspace, fullReader: Bool = false) throws {
        let scheme: ColorScheme = dark ? .dark : .light
        try mount(AnyView(VisitorFoldProbeView(scene: probe, workspace: workspace, fullReader: fullReader)
            .environment(\.colorScheme, scheme)
            .environment(\.duetPalette, DuetPalette.resolved(for: scheme, theme: .unbound))
            .environment(\.scenePhase, .active)
            .frame(width: size.width, height: size.height)))
    }

    func visitorDockBelowPage() async throws {
        let send = try await resolve("artifacts.visitor-comments.send", actionable: true)
        let page = try #require(web)
        let surface = window.convertToScreen(page.convert(page.bounds, to: nil))
        let frame = try #require(send.frame)
        #expect(frame.maxY <= surface.minY + 1)
        #expect(frame.minX >= surface.minX && frame.maxX <= surface.maxX)
        // The 12 point footer, caption, and caption spacing are below Send.
        // An unfilled height cap must not leave a second gap below the card.
        #expect((24...58).contains(frame.minY - window.frame.minY))
    }

    func visitorPinIsVisible() async throws {
        let view = try #require(web)
        var hit: String?
        do {
            try await until("the visible selected visitor badge beside its spot", seconds: 4) {
                hit = try? await view.callAsyncJavaScript("""
                    const target = document.getElementById('arrival');
                    const rect = target.getBoundingClientRect();
                    const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
                    const atSpot = document.elementsFromPoint(x, y).map(el => el.localName);
                    const onText = document.elementFromPoint(rect.right - 1, y)?.localName;
                    const besideSpot = document.elementFromPoint(rect.right + 16, y)?.localName;
                    return JSON.stringify({ x, y, atSpot, onText, besideSpot, innerHeight, scrollY });
                    """, arguments: [:], in: nil, contentWorld: .page) as? String
                return hit?.contains("\"onText\":\"span\"") == true &&
                    hit?.contains("\"besideSpot\":\"unbound-marks\"") == true
            }
        } catch {
            throw OCError("The selected visitor badge did not get the pointer hit beside its spot: \(hit ?? "no page geometry").")
        }
    }

    func showTabletPanel(_ panel: OCVisitorReviewPanel, available: CGFloat? = nil) throws {
        let palette = DuetPalette.resolved(for: .light, theme: .unbound)
        let content = HStack(spacing: 0) {
            Spacer(minLength: 0)
            panel.frame(width: 427)
        }
        .environment(\.duetPalette, palette)
        .environment(\.colorScheme, .light)
        // The offscreen host is not a foreground app; exercise the panel as the active scene.
        .environment(\.scenePhase, .active)
        .frame(width: size.width, height: available ?? size.height)
        .frame(height: size.height, alignment: .top)
        .background(palette.background)
        try mount(AnyView(content))
    }

    func showDictationControl(_ control: some View) throws {
        try mount(AnyView(control.environment(\.scenePhase, .active)
            .frame(width: size.width, height: size.height)))
    }

    func checkDisabled(_ name: String) async throws {
        let element = try await resolve(name)
        #expect(!element.matches(name, actionable: true))
        #expect(!element.press())
    }

    func checkCompactVisitorSelection() async throws {
        let row = try await resolve("artifacts.visitor-comments.comment.1", actionable: true)
        let note = try await resolve("artifacts.visitor-comments.note")
        let send = try await resolve("artifacts.visitor-comments.send", actionable: true)
        let mic = try await resolve("artifacts.comments.dictation", actionable: true)
        let (rowFrame, noteFrame, sendFrame) = (try #require(row.frame), try #require(note.frame), try #require(send.frame))
        let micFrame = try #require(mic.frame)
        #expect(abs(noteFrame.midY - sendFrame.midY) < 8 && noteFrame.maxX <= micFrame.minX)
        #expect(abs(micFrame.midY - sendFrame.midY) < 8 && micFrame.maxX <= sendFrame.minX)
        #expect(rowFrame.minY >= max(noteFrame.maxY, micFrame.maxY, sendFrame.maxY))
        #expect(sendFrame.minY >= window.frame.maxY - 317)
    }

    func showReaderProbe(_ scene: VisitorReaderProbe, available: CGFloat, width: CGFloat,
                         showsReview: Bool) throws {
        let content = VisitorReaderProbeView(scene: scene, showsReview: showsReview)
            .frame(width: width, height: available, alignment: .top)
            .frame(width: size.width, height: size.height, alignment: .topTrailing)
        try mount(AnyView(content))
    }

    func readerGeometry() async throws -> [Double]? {
        guard let web else { return nil }
        return try? await web.callAsyncJavaScript("""
            const label = document.getElementById('arrival');
            if (!label) return null;
            const text = document.createRange();
            text.selectNodeContents(label);
            const box = text.getBoundingClientRect();
            return [innerHeight, box.top, box.bottom, scrollY, innerWidth];
            """, arguments: [:], in: nil, contentWorld: .page) as? [Double]
    }

    private func mount(_ content: AnyView) throws {
        try isolated()
        host = NSHostingView(rootView: content)
        host.wantsLayer = true
        window.contentView = host
        window.orderBack(nil)
        try isolated()
        refresh()
    }

    func returned(to session: String) async throws {
        try await until("automatic dismissal to \(session)") { self.returnSession == session }
        try #require(!has("artifacts.detail.close"))
    }

    func page(_ line: String) async throws {
        try await until("WebKit preview of \(line)") {
            guard let web = self.web else { return false }
            return (try? await web.callAsyncJavaScript("""
                return document.getElementById('route-note')?.innerText === line
                    && matchMedia('(prefers-color-scheme: dark)').matches === dark;
                """, arguments: ["line": line, "dark": self.dark], in: nil, contentWorld: .page)) as? Bool == true
        }
    }

    func control(_ name: String) async throws {
        _ = try await resolve(name, actionable: true)
    }

    func visitorPins(at labels: [String]) async throws {
        try await until("the exact visitor pins in the live WebKit document") {
            guard let web = self.web, let coordinator = web.navigationDelegate as? OCArtifactPage.Coordinator,
                  let layer = coordinator.page.marks, layer.marks.isEmpty, !layer.picking,
                  layer.visitors.map(\.nearby).sorted() == labels.sorted() else { return false }
            // The isolated script owns a closed overlay. Check a real hit beside
            // each synthetic label, not the number of occupied horizontal bands.
            return (try? await web.callAsyncJavaScript("""
                const overlay = document.querySelector('unbound-marks');
                if (!overlay) return false;
                return targets.every(id => {
                    const label = document.getElementById(id);
                    if (!label) return false;
                    const text = document.createRange();
                    text.selectNodeContents(label);
                    const rect = text.getBoundingClientRect();
                    if (!rect || rect.top < 0 || rect.bottom >= innerHeight) return false;
                    const center = rect.top + rect.height / 2;
                    for (let x = rect.left + 2; x < rect.right; x += 4) {
                        if (document.elementFromPoint(x, center) === overlay) return false;
                    }
                    for (let y = Math.max(0, rect.top - 24); y < Math.min(innerHeight, rect.bottom + 52); y += 4)
                        for (let x = Math.max(0, rect.left - 12); x < Math.min(innerWidth, rect.right + 164); x += 8)
                            if (document.elementFromPoint(x, y) === overlay) return true;
                    return false;
                });
                """, arguments: ["targets": ["lighthouse-caption", "west-beach"]], in: nil, contentWorld: .page)) as? Bool == true
        }
    }

    func visitorBarBelowPage() async throws {
        let bar = try await resolve("artifacts.visitor-comments", actionable: true)
        let page = try #require(web)
        let surface = window.convertToScreen(page.convert(page.bounds, to: nil))
        let button = try #require(bar.frame)
        #expect(!button.isEmpty && button.maxY <= surface.minY + 1, "The WebKit surface covers the visitor comments bar.")
    }

    func marker(_ name: String) async throws {
        _ = try await resolve(name)
    }

    func press(_ name: String) async throws {
        let element = try await resolve(name, actionable: true)
        try isolated()
        let pressed = element.press()
        // AppKit segments may invoke the target while returning false. The
        // caller verifies the actual loaded version, not the BOOL return.
        try #require(pressed || element.role == "AXRadioButton", "Could not press \(name) in the AppKit host.")
        try isolated()
    }

    func pinRoute(_ line: String) async throws {
        var mounted: WKWebView?
        var coordinates: [Double]?
        do {
            try await until("the exact HTML route to be ready for pinning") {
                guard let view = self.web else { return false }
                mounted = view
                coordinates = try? await self.routePoint(in: view, line: line, pinned: false)
                return coordinates != nil
            }
        } catch {
            if let mounted {
                try await dumpRouteReadiness(in: mounted, line: line)
            }
            throw error
        }
        let view = try #require(mounted)
        let position = try #require(coordinates)
        let bounds = view.bounds
        let point = CGPoint(x: bounds.minX + bounds.width * CGFloat(position[0]),
                            y: bounds.minY + bounds.height * CGFloat(view.isFlipped ? position[1] : 1 - position[1]))
        try isolated()
        try #require(view === web && view.window === window && window.windowNumber > 0 && bounds.contains(point))
        let target = try #require(view.hitTest(view.convert(point, to: view.superview)), "No WebKit view under the fixture route.")
        try #require(target.window === window && (target === view || target.isDescendant(of: view)))
        let location = view.convert(point, to: nil)
        let time = ProcessInfo.processInfo.systemUptime
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                                  timestamp: time, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                                timestamp: time, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        // The invisible window does not expose its WebKit subtree to AX. Deliver
        // the pair directly to its hit-tested native view, not through AppKit's
        // window/application dispatcher. WebKit produces the trusted DOM click.
        target.mouseDown(with: down)
        try isolated()
        target.mouseUp(with: up)
        try isolated()
        try await marker("About " + line)
    }

    func routePinIsVisible(_ line: String) async throws {
        try await until("the WebKit pin at the selected route") {
            guard let view = self.web else { return false }
            return (try? await self.routePoint(in: view, line: line, pinned: true)) != nil
        }
    }

    private func routePoint(in view: WKWebView, line: String, pinned: Bool) async throws -> [Double]? {
        // Geometry/readback only. Never send a DOM event or call the mark bridge.
        let value = try await view.callAsyncJavaScript("""
            const part = document.getElementById('route-note');
            if (part?.innerText !== line || getComputedStyle(document.body).cursor !== 'pointer') return null;
            const rect = part.getBoundingClientRect(), x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
            const hit = document.elementFromPoint(x, y);
            // The visible button is inside a closed shadow root, so the hit identifies the mark host.
            if (pinned ? hit?.localName !== 'unbound-marks' : !part.contains(hit)) return null;
            return [x / innerWidth, y / innerHeight];
            """, arguments: ["line": line, "pinned": pinned], in: nil, contentWorld: .page)
        guard let point = value as? [Double], point.count == 2, point.allSatisfy({ (0..<1).contains($0) }) else { return nil }
        return point
    }

    private func dumpRouteReadiness(in view: WKWebView, line: String) async throws {
        // Read the installed client script's type, but do not invoke it or the mark bridge.
        let summary = try await view.callAsyncJavaScript("""
            const part = document.getElementById('route-note');
            const rect = part?.getBoundingClientRect();
            const hit = rect && document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
            return JSON.stringify({
                expectedRoute: part?.innerText === line,
                cursor: document.body && getComputedStyle(document.body).cursor,
                centerHitsRoute: !!hit && part.contains(hit),
                markScript: typeof globalThis.unboundMark,
                markOverlay: !!document.querySelector('unbound-marks')
            });
            """, arguments: ["line": line], in: nil, contentWorld: .defaultClient) as? String
        try (summary ?? "No WebKit readiness response.").write(
            to: output.appendingPathComponent("route-readiness.json"), atomically: true, encoding: .utf8)
    }

    func enter(_ text: String, in name: String) async throws {
        let target = try await resolve(name) { $0.role == "AXTextArea" || $0.role == "AXTextField" }
        try isolated()
        func inputs(in view: NSView) -> [NSView] {
            guard !view.isHidden, !(view is WKWebView) else { return [] }
            if let editor = view as? NSTextView, editor.isEditable { return [editor] }
            if let field = view as? NSTextField, field.isEditable && field.isEnabled { return [field] }
            return view.subviews.flatMap { inputs(in: $0) }
        }
        let candidates = inputs(in: host)
        let matches = candidates.filter { input in
            guard candidates.count > 1, let frame = target.frame else { return candidates.count == 1 }
            return frame.intersects(window.convertToScreen(input.convert(input.bounds, to: nil)))
        }
        let input = try #require(matches.count == 1 ? matches.first : nil,
                                 "Expected one editable AppKit view at \(name), found \(matches.map { type(of: $0) }).")
        try #require(input.window === window && window.makeFirstResponder(input))
        let editor = try #require(window.firstResponder as? NSTextView, "The hosted field did not open a native text editor.")
        try isolated()
        try #require(editor.window === window && editor.isEditable && editor.string.isEmpty)
        // Use the fixture's own input client; never dispatch a key event or use the clipboard.
        editor.insertText(text, replacementRange: editor.selectedRange())
        try isolated()
        try await until("the native comment editor to reflect the note") {
            self.elements.contains { $0.matches(name) && $0.value == text }
        }
    }

    func has(_ name: String) -> Bool { elements.contains { $0.matches(name) } }

    func until(_ name: String, seconds: Int = 18, _ ready: () async throws -> Bool) async throws {
        try await prime()
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            try isolated()
            refresh()
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        try dump("failure")
        throw OCError("The isolated Mac mockup window never showed \(name).")
    }

    private func prime() async throws {
        if !primed {
            try await primeAccessibility()
            primed = true
        }
    }

    private func resolve(_ name: String, actionable: Bool = false,
                         matching extra: (MacMockupElement) -> Bool = { _ in true }) async throws -> MacMockupElement {
        try await prime()
        var found: MacMockupElement?
        try await until(name) {
            found = self.elements.first { $0.matches(name, actionable: actionable) && extra($0) }
            return found != nil
        }
        return try #require(found)
    }

    private func isolated() throws {
        let displays = NSScreen.screens
        try #require(!displays.isEmpty && displays.allSatisfy { !$0.frame.intersects(window.frame) }
            && !NSApplication.shared.isActive && !window.isKeyWindow && !window.isMainWindow
            && window.alphaValue == 0 && window.ignoresMouseEvents,
            "The fixture window is no longer isolated from the desktop.")
    }

    private func refresh() {
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
    }

    private func primeAccessibility() async throws {
        // A read of this process alone makes SwiftUI publish its native AX tree.
        let (status, count) = await Task.detached {
            let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
            AXUIElementSetMessagingTimeout(application, 1)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
            return (status.rawValue, (value as? [Any])?.count ?? 0)
        }.value
        try #require(status == AXError.success.rawValue && count > 0,
                     "AppKit did not publish an isolated window to its own AX request (\(status)).")
    }

    private var web: WKWebView? {
        func find(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView, !view.isHidden { return web }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(host)
    }

    private var elements: [MacMockupElement] {
        var seen = Set<ObjectIdentifier>()
        func descendants(_ object: Any, depth: Int) -> [MacMockupElement] {
            guard depth < 45, let native = object as? NSObject,
                  seen.insert(ObjectIdentifier(native)).inserted else { return [] }
            let node = MacMockupElement(native: native)
            return [node] + node.children.flatMap { descendants($0, depth: depth + 1) }
        }
        return descendants(window, depth: 0) + descendants(host, depth: 0)
    }

    private func dump(_ name: String) throws {
        try elements.map(\.description).joined(separator: "\n")
            .write(to: output.appendingPathComponent(name + ".ax.txt"), atomically: true, encoding: .utf8)
    }

    func capture(_ name: String) async throws {
        try isolated()
        refresh()
        let view = try #require(web)
        let native = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: native)
        // WebKit can draw on its own surface. Capture that live surface from
        // the hosted view, then composite only its exact AppKit bounds.
        let page = try await view.takeSnapshot(configuration: nil)
        try isolated()
        let pageRaster = try #require(page.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        let columns = stride(from: 0, to: pageRaster.pixelsWide, by: max(1, pageRaster.pixelsWide / 20))
        let rows = stride(from: 0, to: pageRaster.pixelsHigh, by: max(1, pageRaster.pixelsHigh / 20))
        var colors = Set<Int>()
        for y in rows {
            for x in columns {
                guard let color = pageRaster.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                // Quantize away noise: the guide has contrasting page, map and ink colors.
                let r = Int(color.redComponent * 31), g = Int(color.greenComponent * 31), b = Int(color.blueComponent * 31)
                colors.insert(r * 1024 + g * 32 + b)
            }
        }
        try #require(colors.count > 2, "WebKit returned a blank or incomplete preview for \(name).")
        var webFrame = host.convert(view.bounds, from: view)
        if host.isFlipped { webFrame.origin.y = host.bounds.height - webFrame.maxY }
        try #require(host.bounds.contains(webFrame) && !webFrame.isEmpty)
        let nativeFrame = host.bounds
        let pageFrame = webFrame
        let chrome = NSImage(size: nativeFrame.size)
        chrome.addRepresentation(native)
        let image = NSImage(size: nativeFrame.size, flipped: false) { _ in
            chrome.draw(in: nativeFrame)
            page.draw(in: pageFrame)
            return true
        }
        let raster = try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        let png = try #require(raster.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
        try dump(name)
    }

    func captureVisitorQuote(_ batch: OCVisitorFeedbackBatch) throws {
        let scheme: ColorScheme = dark ? .dark : .light
        let palette = DuetPalette.resolved(for: scheme, theme: .unbound)
        host.rootView = AnyView(
            OCVisitorQuoteCard(batch: batch).padding(16)
                .background(palette.subtle, in: .rect(cornerRadius: 16))
                .frame(maxWidth: 478)
                .frame(width: size.width, height: size.height)
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
        )
        try isolated()
        refresh()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent("06-native-visitor-quote-card.png"), options: .atomic)
        try dump("06-native-visitor-quote-card")
    }
}

/// Native SwiftUI and WebKit nodes expose individual AppKit selectors without
/// all adopting NSAccessibilityProtocol. Use the same dispatch as Settings.
@MainActor private struct MacMockupElement {
    let native: NSObject

    private func read(_ selector: Selector) -> Any? {
        guard native.responds(to: selector) else { return nil }
        return native.perform(selector)?.takeUnretainedValue()
    }

    private func flag(_ selector: Selector) -> Bool {
        guard native.responds(to: selector), let implementation = native.method(for: selector) else { return false }
        typealias AXBoolMethod = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(implementation, to: AXBoolMethod.self)(native, selector).boolValue
    }

    var children: [Any] { read(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [] }
    var id: String { read(#selector(NSAccessibilityProtocol.accessibilityIdentifier)) as? String ?? "" }
    var label: String { read(#selector(NSAccessibilityProtocol.accessibilityLabel)) as? String ?? "" }
    var title: String { read(#selector(NSAccessibilityProtocol.accessibilityTitle)) as? String ?? "" }
    var value: String { read(#selector(NSAccessibilityProtocol.accessibilityValue)).map { String(describing: $0) } ?? "" }
    var role: String { read(#selector(NSAccessibilityProtocol.accessibilityRole)) as? String ?? "" }
    var frame: CGRect? {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard native.responds(to: selector), let implementation = native.method(for: selector) else { return nil }
        typealias AXFrameMethod = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(implementation, to: AXFrameMethod.self)(native, selector)
    }
    var description: String { "\(role) id=\(id.debugDescription) label=\(label.debugDescription) title=\(title.debugDescription) value=\(value.debugDescription)" }

    func matches(_ name: String, actionable: Bool = false) -> Bool {
        if actionable {
            return [id, label, title, value].contains(name)
                && native.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
                && flag(#selector(NSAccessibilityProtocol.isAccessibilityEnabled))
        }
        return id == name || [label, title, value].contains { $0.contains(name) }
    }

    func press() -> Bool { flag(#selector(NSAccessibilityProtocol.accessibilityPerformPress)) }
}
#endif
