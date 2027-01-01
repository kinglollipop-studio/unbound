#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCArtifactAnswerBarMacTests {
    @Test(.timeLimit(.minutes(1))) func expectedSixAnswersStayQuietUntilAllAreAnsweredThenSend() async throws {
        let fixture = try AnswerBarFixture(expected: 6)
        defer { fixture.close() }
        try await fixture.show()
        let base = try await fixture.pageMetrics()

        #expect(fixture.element("artifacts.answers.summary") == nil)
        for step in 0..<6 {
            try await fixture.chooseFirstOption()
            let summary = step == 5 ? "All 6 answered" : "\(step + 1) of 6 answered"
            let label = try await fixture.until("the answers bar to say \(summary)") {
                fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == summary ? summary : nil
            }
            #expect(label == summary)
            let metrics = try await fixture.pageMetrics()
            #expect(metrics.height == base.height, "The page viewport changed when the bar showed.")
            #expect(abs(metrics.webHeight - base.webHeight) < 1, "The WebKit frame changed when the bar showed.")
            #expect(metrics.gap > 0)
            #expect(abs(metrics.questionTop - base.questionTop) < 1, "The page jumped when the bar showed.")
            #expect(metrics.scroll == base.scroll)
            #expect(metrics.nextBottom <= metrics.height - metrics.gap + 1, "The page's Next button sits under the bar.")
            if step < 5 {
                #expect(fixture.element("artifacts.answers.send") == nil, "Early answers should not show a prominent Send in the bar.")
                try await fixture.nextQuestion(expecting: step + 1)
            }
        }
        let send = try #require(fixture.element("artifacts.answers.send", actionable: true))
        #expect(fixture.label(of: send) == "Send answers")
        try #require(fixture.press(send))
        let sent = try await fixture.until("the sent bar") { fixture.element("artifacts.answers.sent") }
        #expect(fixture.label(of: sent) == "Answers sent")
        #expect(fixture.element("artifacts.answers.send") == nil)
        let prompts = try await fixture.until("one sent prompt") { fixture.sentPrompts.count == 1 ? fixture.sentPrompts : nil }
        let text = try #require(prompts.first)
        for index in 1...6 { #expect(text.contains("\(index). ")) }
        #expect(text.contains("art_bar"))
        let after = try await fixture.pageMetrics()
        #expect(after.height == base.height)

        // Keep the old page working when it cannot ask for a count.
        let plain = try AnswerBarFixture(expected: nil)
        defer { plain.close() }
        try await plain.show()
        try await plain.chooseFirstOption()
        let plainSummary = try await plain.until("the plain one answer bar") {
            plain.element("artifacts.answers.summary").map { plain.label(of: $0) } == "1 answer" ? true : nil
        }
        #expect(plainSummary)
        let plainSend = try #require(plain.element("artifacts.answers.send", actionable: true))
        #expect(plain.label(of: plainSend) == "Send")
    }

    @Test(.timeLimit(.minutes(4))) func capturesLightAndDarkPicturesAtMacAndUnfoldedDuoProportions() async throws {
        let folder = ProcessInfo.processInfo.environment["ANSWER_BAR_PICTURES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appending(path: "answer-bar-pictures", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sizes: [(String, CGSize)] = [("mac", CGSize(width: 900, height: 700)),
                                         ("duo", CGSize(width: 951, height: 480))]
        for (device, size) in sizes {
            for dark in [false, true] {
                let theme = dark ? "dark" : "light"
                let fixture = try AnswerBarFixture(expected: 6)
                defer { fixture.close() }
                try await fixture.show(dark: dark, size: size)
                try await Task.sleep(for: .milliseconds(600))
                try await fixture.capture("\(device)-\(theme)-before-first-answer", into: folder, gap: 0)
                try await fixture.chooseFirstOption()
                let _: Bool = try await fixture.until("\(device)-\(theme) 1 of 6") {
                    fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == "1 of 6 answered" ? true : nil
                }
                let firstMetrics = try await fixture.pageMetrics()
                let gap = CGFloat(firstMetrics.gap)
                try await Task.sleep(for: .milliseconds(400))
                try await fixture.capture("\(device)-\(theme)-after-1-of-6", into: folder, gap: gap)
                let summary = try #require(fixture.element("artifacts.answers.summary", actionable: true))
                try #require(fixture.press(summary))
                let _: Bool = try await fixture.until("\(device)-\(theme) the list") { fixture.element("artifacts.answers.list.send") != nil ? true : nil }
                try await Task.sleep(for: .milliseconds(600))
                try await fixture.capture("\(device)-\(theme)-list-open", into: folder, gap: gap)
                let done = try #require(fixture.element("artifacts.answers.list.done", actionable: true))
                try #require(fixture.press(done))
                let _: Bool = try await fixture.until("\(device)-\(theme) the list to close") {
                    fixture.element("artifacts.answers.list.send") == nil && fixture.element("artifacts.answers.summary") != nil ? true : nil
                }
                try await Task.sleep(for: .milliseconds(400))
                for step in 1..<6 {
                    try await fixture.nextQuestion(expecting: step)
                    try await fixture.chooseFirstOption()
                    let label = step == 5 ? "All 6 answered" : "\(step + 1) of 6 answered"
                    let _: Bool = try await fixture.until(label) {
                        fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == label ? true : nil
                    }
                }
                let allMetrics = try await fixture.pageMetrics()
                let allGap = CGFloat(allMetrics.gap)
                try await Task.sleep(for: .milliseconds(500))
                try await fixture.capture("\(device)-\(theme)-all-answered", into: folder, gap: allGap)
                let send = try #require(fixture.element("artifacts.answers.send", actionable: true))
                try #require(fixture.press(send))
                let _: Bool = try await fixture.until("\(device)-\(theme) sent") { fixture.element("artifacts.answers.sent") != nil ? true : nil }
                let sentMetrics = try await fixture.pageMetrics()
                let sentGap = CGFloat(sentMetrics.gap)
                try await Task.sleep(for: .milliseconds(500))
                try await fixture.capture("\(device)-\(theme)-sent", into: folder, gap: sentGap)
            }
        }
        print("ANSWER_BAR_PICTURES_WRITTEN \(folder.path)")
    }

    @Test(.timeLimit(.minutes(1))) func unfoldedDuoWindowKeepsThePageButtonAboveTheBar() async throws {
        let fixture = try AnswerBarFixture(expected: 6)
        defer { fixture.close() }
        try await fixture.show(size: CGSize(width: 951, height: 480))
        let base = try await fixture.pageMetrics()
        try await fixture.chooseFirstOption()
        let _: Bool = try await fixture.until("the one of six bar at Duo size") {
            fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == "1 of 6 answered" ? true : nil
        }
        let metrics = try await fixture.pageMetrics()
        #expect(metrics.height == base.height)
        #expect(abs(metrics.webHeight - base.webHeight) < 1)
        #expect(metrics.gap > 0)
        #expect(metrics.scroll == base.scroll)
        #expect(metrics.nextBottom <= metrics.height - metrics.gap + 1, "The page's Next button sits under the bar.")
    }

    @Test(.timeLimit(.minutes(1))) func authoredRootPaddingIsKeptWithAndWithoutTheBar() async throws {
        let inline = try AnswerBarFixture(expected: nil, rootInline: "padding-bottom: 17px")
        defer { inline.close() }
        try await inline.show()
        let inlinePadding = try await inline.pageValue(
            "return getComputedStyle(document.documentElement).paddingBottom;") as? String
        #expect(inlinePadding == "17px")

        let sheet = try AnswerBarFixture(expected: 6, rootRule: "html { padding-bottom: 13px; }")
        defer { sheet.close() }
        try await sheet.show()
        let before = try await sheet.pageValue("""
            const s = getComputedStyle(document.documentElement);
            return Math.round(parseFloat(s.paddingBottom)) + ' ' + s.getPropertyValue('--unbound-safe-bottom').trim();
            """) as? String
        #expect(before == "13 0px")
        try await sheet.chooseFirstOption()
        let _: Bool = try await sheet.until("the one of six bar") {
            sheet.element("artifacts.answers.summary").map { sheet.label(of: $0) } == "1 of 6 answered" ? true : nil
        }
        let during = try await sheet.pageValue("""
            const s = getComputedStyle(document.documentElement);
            return Math.round(parseFloat(s.paddingBottom)) + ' ' +
              Math.round(parseFloat(s.getPropertyValue('--unbound-safe-bottom')));
            """) as? String
        let parts = (during ?? "").split(separator: " ").compactMap { Int($0) }
        #expect(parts.count == 2)
        if parts.count == 2 {
            #expect(parts[0] == 13 + parts[1])
            #expect(parts[1] > 0)
        }
    }

    @Test(.timeLimit(.minutes(1))) func pendingSendOffersEditAnswersAndReturnsToEditing() async throws {
        let fixture = try AnswerBarFixture(expected: nil)
        defer { fixture.close() }
        try await fixture.show()
        try await fixture.chooseOption("Cards")
        let send = try await fixture.until("the Send button") { fixture.element("artifacts.answers.send", actionable: true) }
        #expect(fixture.label(of: send) == "Send")
        _ = AnswerBarWire.failPrompt.withLock { $0.insert(fixture.hostName) }
        try #require(fixture.press(send))
        _ = try await fixture.until("the failed first send") { fixture.element("artifacts.answers.problem") }
        let retry = try #require(fixture.element("artifacts.answers.send", actionable: true))
        #expect(fixture.label(of: retry) == "Retry sending")
        let edit = try #require(fixture.element("artifacts.answers.discard", actionable: true))
        #expect(fixture.label(of: edit) == "Edit answers")
        let summary = try #require(fixture.element("artifacts.answers.summary", actionable: true))
        try #require(fixture.press(summary))
        let listEdit = try await fixture.until("Edit answers in the list") {
            fixture.element("artifacts.answers.list.edit", actionable: true)
        }
        #expect(fixture.label(of: listEdit) == "Edit answers")
        let done = try #require(fixture.element("artifacts.answers.list.done", actionable: true))
        try #require(fixture.press(done))
        let _: Bool = try await fixture.until("the list to close") {
            fixture.element("artifacts.answers.summary") != nil && fixture.element("artifacts.answers.list.edit") == nil ? true : nil
        }
        try #require(fixture.press(edit))
        let _: Bool = try await fixture.until("editing again") {
            fixture.element("artifacts.answers.discard") == nil && fixture.element("artifacts.answers.problem") == nil
                && fixture.element("artifacts.answers.send").map { fixture.label(of: $0) } == "Send" ? true : nil
        }
        try await fixture.chooseOption("Story")
        let updated = try await fixture.until("the edited answer") {
            fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == "1 answer" ? true : nil
        }
        #expect(updated)
        let summaryAgain = try #require(fixture.element("artifacts.answers.summary", actionable: true))
        try #require(fixture.press(summaryAgain))
        let texts = try await fixture.until("the edited answer in the list") { () -> [String]? in
            let labels = fixture.labelsInSheets()
            return labels.contains(where: { $0.contains("Which layout should the launch page use?") }) ? labels : nil
        }
        let joined = texts.joined(separator: "\n")
        #expect(joined.contains("Story"))
        #expect(!joined.contains("Cards"))
        let listSend = try #require(fixture.element("artifacts.answers.list.send", actionable: true))
        try #require(fixture.press(listSend))
        let sent = try await fixture.until("the sent bar after editing") { fixture.element("artifacts.answers.sent") }
        #expect(fixture.label(of: sent) == "Answers sent")
        let prompts = try await fixture.until("the prompt after editing") { fixture.sentPrompts.count == 2 ? fixture.sentPrompts : nil }
        #expect(prompts.first?.contains("Cards") == true)
        let message = try #require(prompts.last)
        #expect(message.contains("Story"))
        #expect(!message.contains("Cards"))
    }

    @Test(.timeLimit(.minutes(1))) func openingTheListShowsReadableAnswersWithoutBoilerplateAndSendsEarly() async throws {
        let fixture = try AnswerBarFixture(expected: 6)
        defer { fixture.close() }
        try await fixture.show()
        try await fixture.chooseFirstOption()
        let summary = try await fixture.until("the quiet one of six bar") { fixture.element("artifacts.answers.summary") }
        #expect(fixture.label(of: summary) == "1 of 6 answered")
        try #require(fixture.press(summary))
        let texts = try await fixture.until("the answers list") { () -> [String]? in
            let labels = fixture.labelsInSheets()
            return labels.contains(where: { $0.contains("Which layout should the launch page use?") }) ? labels : nil
        }
        let joined = texts.joined(separator: "\n")
        #expect(joined.contains("Which layout should the launch page use?"))
        #expect(joined.contains("Cards"))
        #expect(!joined.contains("My answers to the artifact"))
        #expect(!joined.contains("art_bar"))
        let send = try #require(fixture.element("artifacts.answers.list.send", actionable: true))
        try #require(fixture.press(send))
        let sent = try await fixture.until("the sent bar after sending from the list") { fixture.element("artifacts.answers.sent") }
        #expect(fixture.label(of: sent) == "Answers sent")
        let prompts = try await fixture.until("the early prompt") { fixture.sentPrompts.count == 1 ? fixture.sentPrompts : nil }
        let message = try #require(prompts.first)
        #expect(message.contains("Which layout should the launch page use?"))
        #expect(message.contains("Cards"))
        #expect(message.contains("art_bar"))
    }
}

/// Real SwiftUI and WebKit over an invented six-question page, with only OpenCode's HTTP responses replaced.
@MainActor final class AnswerBarFixture {
    let hostName: String
    let api: OCAPI
    let item: OCArtifactItem
    let workspace: OCWorkspace
    private let defaultsName: String
    private let defaults: UserDefaults
    private var host: NSHostingView<AnyView>
    private let window: NSWindow
    private let expected: Int?
    private let rootRule: String?
    private let rootInline: String?
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

    init(expected: Int?, rootRule: String? = nil, rootInline: String? = nil) throws {
        let hostName = "answer-bar-\(UUID().uuidString.lowercased()).invalid"
        self.hostName = hostName
        self.expected = expected
        self.rootRule = rootRule
        self.rootInline = rootInline
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AnswerBarWire.self]
        api = try OCAPI(baseURL: #require(URL(string: "https://\(hostName)")), token: "fixture-only",
                        transport: URLSession(configuration: configuration))
        item = try #require(OCArtifactItem(published: AnswerBarWire.info, workspace: nil)).shown(in: "ses_reader_task")
        workspace = OCWorkspace(api: api, profile: "answer-bar-" + UUID().uuidString)
        let defaultsName = "org.unbound.answer-bar-fixture." + UUID().uuidString
        self.defaultsName = defaultsName
        defaults = try #require(UserDefaults(suiteName: defaultsName))
        AnswerBarWire.fixtures.withLock { $0[hostName] = .init(expected: expected, rootRule: rootRule, rootInline: rootInline) }
        AnswerBarWire.requests.withLock { $0.removeAll() }
        let app = NSApplication.shared
        try #require(!app.isActive)
        if app.activationPolicy() != .accessory {
            try #require(app.setActivationPolicy(.accessory))
            app.finishLaunching()
        }
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.wantsLayer = true
        window = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 900, height: 700)),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: bounds.maxX + 4096, y: bounds.maxY + 4096))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
    }

    func close() {
        window.attachedSheet?.close()
        window.contentView = nil
        window.close()
        defaults.removePersistentDomain(forName: defaultsName)
        workspace.deactivate()
        api.transport.retire()
        _ = AnswerBarWire.fixtures.withLock { $0.removeValue(forKey: hostName) }
        _ = AnswerBarWire.failPrompt.withLock { $0.remove(hostName) }
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    func show(dark: Bool = false, size: CGSize = CGSize(width: 900, height: 700)) async throws {
        let author = try OCSession(raw: ["id": "ses_author"])
        let reader = try OCSession(raw: ["id": "ses_reader"])
        let task = try OCSession(raw: ["id": "ses_reader_task", "parentID": "ses_reader"])
        workspace.sessions = [author, reader, task]
        workspace.selected = author
        let scheme: ColorScheme = dark ? .dark : .light
        let palette = DuetPalette.resolved(for: scheme, theme: .unbound)
        window.setContentSize(size)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let actions = OCArtifactActions(workspace: workspace, item: item, arrive: {})
        let content = AnyView(
            OCArtifactDetail(library: OCArtifactLibrary(api: api), item: item, actions: actions,
                             pane: OCArtifactPane(close: {}))
                .id(UUID())
                .defaultAppStorage(defaults)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.scenePhase, .active)
                .frame(width: size.width, height: size.height)
                .background(palette.background)
        )
        host = NSHostingView(rootView: content)
        host.wantsLayer = true
        window.contentView = host
        window.orderBack(nil)
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        let _: WKWebView = try await until("the answer page") { self.pages.first { $0.url != nil } }
        let _: Bool = try await until("the page's first question") {
            let ready = try? await self.pageValue("return document.body && document.body.dataset.ready === '1' ? 'yes' : 'no'")
            return ready as? String == "yes" ? true : nil
        }
    }

    var pages: [WKWebView] {
        func find(_ view: NSView) -> [WKWebView] {
            if let web = view as? WKWebView { return [web] }
            return view.subviews.flatMap(find)
        }
        return find(host)
    }

    struct Metrics: Decodable {
        let height: Double
        let webHeight: Double
        let gap: Double
        let nextBottom: Double
        let questionTop: Double
        let scroll: Double
    }

    func pageMetrics() async throws -> Metrics {
        let web = try #require(pages.first)
        let result = try await web.callAsyncJavaScript("""
        const root = document.documentElement;
        const next = document.getElementById('next');
        const question = document.getElementById('question');
        return JSON.stringify({
          height: innerHeight,
          webHeight: \(Double(web.bounds.height)),
          gap: parseFloat(getComputedStyle(root).paddingBottom) || 0,
          nextBottom: next ? next.getBoundingClientRect().bottom : 0,
          questionTop: question ? question.getBoundingClientRect().top : 0,
          scroll: scrollY
        });
        """, arguments: [:], in: nil, contentWorld: .page)
        let raw = try #require(result as? String)
        return try JSONDecoder().decode(Metrics.self, from: Data(raw.utf8))
    }

    func pageValue(_ body: String) async throws -> Any? {
        let web = try #require(pages.first)
        return try await web.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
    }

    func chooseFirstOption() async throws {
        let _: Bool = try await until("an option button") {
            let value = try? await self.pageValue("return document.querySelector('button[data-value]') ? true : false")
            return value as? Bool == true ? true : nil
        }
        _ = try await pageValue("""
        const button = document.querySelector('button[data-value]');
        button.click();
        return true;
        """)
    }

    func chooseOption(_ answer: String) async throws {
        let _: Bool = try await until("the option \(answer)") {
            let value = try? await self.pageValue("return document.querySelector('button[data-value=\"\(answer)\"]') ? true : false")
            return value as? Bool == true ? true : nil
        }
        _ = try await pageValue("""
        document.querySelector('button[data-value="\(answer)"]').click();
        return true;
        """)
    }

    func nextQuestion(expecting index: Int) async throws {
        let _: Bool = try await until("the Next button for question \(index + 1)") {
            let ready = try? await self.pageValue("return document.getElementById('next') && !document.getElementById('next').disabled ? true : false")
            return ready as? Bool == true ? true : nil
        }
        _ = try await pageValue("document.getElementById('next').click(); return true;")
        let _: Bool = try await until("question \(index + 1)") {
            let current = try? await self.pageValue("return document.getElementById('step').textContent")
            return (current as? String)?.contains("\(index + 1) of 6") == true ? true : nil
        }
    }

    private var sheetWindow: NSWindow? {
        if let attached = window.attachedSheet { return attached }
        return NSApp.windows.first { candidate in
            candidate !== window && (candidate.sheetParent === window || candidate.parent === window)
        }
    }

    func capture(_ name: String, into folder: URL, gap: CGFloat) async throws {
        let view = try #require(pages.first)
        let chromeCG = try windowImage(of: host)
        let page = try await view.takeSnapshot(configuration: nil)
        let pageRep = try #require(page.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        let pageCG = try #require(pageRep.cgImage)
        let scale = CGFloat(chromeCG.width) / host.bounds.width
        let parent = try composite(chrome: chromeCG, page: pageCG, web: view, scale: scale, gap: gap)
        guard let sheet = sheetWindow, let sheetView = sheet.contentView, !sheetView.bounds.isEmpty,
              let sheetImage = try? windowImage(of: sheetView) else {
            try save(parent, name: name, into: folder)
            return
        }
        let union = window.frame.union(sheet.frame)
        let width = max(1, Int((union.width * scale).rounded()))
        let height = max(1, Int((union.height * scale).rounded()))
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .high
        ctx.draw(parent, in: placed(window.frame, inside: union, scale: scale))
        ctx.draw(sheetImage, in: placed(sheet.frame, inside: union, scale: scale))
        try save(try #require(ctx.makeImage()), name: name, into: folder)
    }

    private func composite(chrome chromeCG: CGImage, page pageCG: CGImage, web: WKWebView, scale: CGFloat, gap: CGFloat) throws -> CGImage {
        let width = chromeCG.width, height = chromeCG.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let canvas = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                           space: colorSpace, bitmapInfo: info))
        canvas.interpolationQuality = .high
        canvas.draw(chromeCG, in: CGRect(x: 0, y: 0, width: width, height: height))
        var webFrame = host.convert(web.bounds, from: web)
        if host.isFlipped { webFrame.origin.y = host.bounds.height - webFrame.maxY }
        let webRect = CGRect(x: webFrame.minX * scale, y: webFrame.minY * scale,
                             width: webFrame.width * scale, height: webFrame.height * scale)
        canvas.draw(pageCG, in: webRect)
        guard gap > 0 else { return try #require(canvas.makeImage()) }
        let source = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                            space: colorSpace, bitmapInfo: info))
        source.draw(chromeCG, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let src = source.data?.bindMemory(to: UInt8.self, capacity: width * height * 4),
              let dst = canvas.data?.bindMemory(to: UInt8.self, capacity: width * height * 4) else {
            return try #require(canvas.makeImage())
        }
        let minX = max(0, Int((webFrame.minX * scale).rounded()))
        let maxX = min(width, Int((webFrame.maxX * scale).rounded()))
        let webBottom = Int((webFrame.minY * scale).rounded())
        let stripBottom = max(0, min(height, webBottom))
        let stripTop = max(stripBottom, min(height, webBottom + Int(((gap + 16) * scale).rounded())))
        guard maxX > minX + 16, stripTop > stripBottom else { return try #require(canvas.makeImage()) }
        let baseX = minX + 8
        let baseY = min(stripTop - 1, stripBottom + 4)
        let baseIndex = ((height - 1 - baseY) * width + baseX) * 4
        let base = (src[baseIndex], src[baseIndex + 1], src[baseIndex + 2], src[baseIndex + 3])
        for y in stripBottom..<stripTop {
            let row = height - 1 - y
            for x in minX..<maxX {
                let index = (row * width + x) * 4
                let r = Int(src[index]), g = Int(src[index + 1]), b = Int(src[index + 2]), a = Int(src[index + 3])
                let diff = max(abs(r - Int(base.0)), max(abs(g - Int(base.1)), max(abs(b - Int(base.2)), abs(a - Int(base.3)))))
                guard diff > 4 else { continue }
                let inv = 255 - a
                dst[index] = UInt8(min(255, r + (Int(dst[index]) * inv + 127) / 255))
                dst[index + 1] = UInt8(min(255, g + (Int(dst[index + 1]) * inv + 127) / 255))
                dst[index + 2] = UInt8(min(255, b + (Int(dst[index + 2]) * inv + 127) / 255))
                dst[index + 3] = UInt8(min(255, a + (Int(dst[index + 3]) * inv + 127) / 255))
            }
        }
        return try #require(canvas.makeImage())
    }

    private func windowImage(of view: NSView) throws -> CGImage {
        view.window?.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    private func placed(_ frame: NSRect, inside union: NSRect, scale: CGFloat) -> CGRect {
        CGRect(x: (frame.minX - union.minX) * scale, y: (frame.minY - union.minY) * scale,
               width: frame.width * scale, height: frame.height * scale)
    }

    private func save(_ image: CGImage, name: String, into folder: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: folder.appending(path: name + ".png"), options: .atomic)
    }

    func label(of element: NSObject) -> String {
        (element.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel))
         ? element.perform(#selector(NSAccessibilityProtocol.accessibilityLabel))?.takeUnretainedValue() as? String : nil) ?? ""
    }

    func element(_ name: String, actionable: Bool = false) -> NSObject? {
        func find(_ node: Any, depth: Int, seen: inout Set<ObjectIdentifier>) -> NSObject? {
            guard depth < 50, let object = node as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ selector: Selector) -> Any? {
                guard object.responds(to: selector) else { return nil }
                return object.perform(selector)?.takeUnretainedValue()
            }
            if read(#selector(NSAccessibilityProtocol.accessibilityIdentifier)) as? String == name,
               !actionable || object.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)) {
                return object
            }
            for child in read(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [] {
                if let match = find(child, depth: depth + 1, seen: &seen) { return match }
            }
            return nil
        }
        var seen = Set<ObjectIdentifier>()
        for root in roots() {
            if let found = find(root, depth: 0, seen: &seen) { return found }
        }
        return nil
    }

    func labelsInSheets() -> [String] {
        func labels(_ node: Any, depth: Int) -> [String] {
            guard depth < 50, let object = node as? NSObject else { return [] }
            var found: [String] = []
            for selector in [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityTitle),
                             #selector(NSAccessibilityProtocol.accessibilityValue)] where object.responds(to: selector) {
                if let text = object.perform(selector)?.takeUnretainedValue() as? String, !text.isEmpty { found.append(text) }
            }
            let children = object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren))
                ? object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [Any] ?? [] : []
            return found + children.flatMap { labels($0, depth: depth + 1) }
        }
        return sheetRoots().flatMap { labels($0, depth: 0) }
    }

    private func roots() -> [Any] {
        var list: [Any] = [window, host]
        list.append(contentsOf: sheetRoots())
        return list
    }

    private func sheetRoots() -> [Any] {
        var sheets: [NSWindow] = []
        if let attached = window.attachedSheet { sheets.append(attached) }
        for candidate in NSApp.windows where candidate !== window && (candidate.sheetParent === window || candidate.parent === window) {
            if !sheets.contains(where: { $0 === candidate }) { sheets.append(candidate) }
        }
        return sheets.compactMap { $0.contentView }
    }

    func press(_ element: NSObject) -> Bool {
        let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard element.responds(to: selector), let implementation = element.method(for: selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(implementation, to: Press.self)(element, selector).boolValue
    }

    func until<Result>(_ description: String, _ condition: @MainActor () async -> Result?) async throws -> Result {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            if let result = await condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        let result = await condition()
        return try #require(result, "Timed out waiting for \(description).")
    }

    var sentPrompts: [String] {
        AnswerBarWire.requests.withLock { rows in
            rows.compactMap { row in
                guard row.route == "POST /api/session/ses_reader/prompt", let text = row.body?["text"].string else { return nil }
                return text
            }
        }
    }
}
#endif
