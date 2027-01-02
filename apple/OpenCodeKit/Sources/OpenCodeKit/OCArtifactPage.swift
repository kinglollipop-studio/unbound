import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

#if os(macOS)
typealias OCArtifactRepresentable = NSViewRepresentable
#else
typealias OCArtifactRepresentable = UIViewRepresentable
#endif

/// Reads one file of an artifact by its path inside the artifact.
typealias OCArtifactRead = @Sendable (String) async throws -> Data

/// What a page in an artifact may do: run its own code and show its own files. It has no network, no camera or
/// microphone, no other pages, and never sees the server's address or the pairing credential.
enum OCArtifactSandbox {
    static let scheme = "unbound-artifact"

    static let policy = [
        "default-src 'none'",
        "script-src \(scheme): blob: 'unsafe-inline' 'unsafe-eval'",
        "style-src \(scheme): 'unsafe-inline'",
        "img-src \(scheme): data: blob:",
        "font-src \(scheme): data:",
        "media-src \(scheme): data: blob:",
        "connect-src \(scheme): data: blob:",
        "worker-src blob:",
        "frame-src \(scheme): blob: data:",
        "base-uri 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    static let networkRules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^\(scheme):"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}]
    """

    /// Peer connections are the one network path a content policy does not cover.
    static let withoutPeerConnections = """
    for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
      Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false });
    }
    """

    /// The space around a page that says nothing about its own.
    private static let edge = "margin:0 auto;padding:24px 20px"
    /// Plain text is easier to read in a column.
    private static let column = "max-width:42em;" + edge

    /// Comes before the page's own markup, so the page cannot loosen the policy.
    /// Its look is in the first layer, so any style of the page wins, one in a later layer too.
    private static func head(_ scheme: String, body: String = OCArtifactSandbox.column) -> String { """
    <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(policy)">
    <meta http-equiv="x-dns-prefetch-control" content="off">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <style>@layer app{:where(:root){color-scheme:\(scheme)}:where(body){font:17px/1.55 -apple-system,system-ui,sans-serif;\(body);overflow-wrap:break-word}:where(body>:not(section,.slide,script,style)){max-width:100%}:where(img,svg,video){max-width:100%;height:auto}}</style>

    """ }

    @MainActor private static var compiled: Task<WKContentRuleList?, Never>?

    /// Every page shares one copy. Nil when WebKit cannot install it, and then no page opens until a later try works.
    @MainActor static func rules() async -> WKContentRuleList? {
        let task = compiled ?? Task { @MainActor in
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "OpenCodeArtifactPage", encodedContentRuleList: networkRules)
        }
        compiled = task
        let rules = await task.value
        if rules == nil, compiled == task { compiled = nil }
        return rules
    }

    static func page(_ html: Data, style: OCPageStyle? = nil) -> Data {
        if let style { return Data((head("light dark") + "<style>\(style.css)</style>\n").utf8) + html }
        let text = String(decoding: html, as: UTF8.self)
        // A page with colors of its own is often made for white paper. It is dark only when it says how.
        let colored = text.contains("color") || text.contains("background") || text.contains("stylesheet")
        let dark = !colored || text.contains("prefers-color-scheme")
        return Data(head(dark ? "light dark" : "light", body: designed(text) ? "margin:0" : wide(text) ? edge : column).utf8) + html
    }

    /// A page that lays out its own body gets the whole width, not a column for reading.
    static func designed(_ page: String) -> Bool {
        page.range(of: #"<html\b[^>]*data-look\s*=\s*["']?own"#, options: [.regularExpression, .caseInsensitive]) != nil
            || page.range(of: #"(^|[}\s,>])body\b[^{}<]*\{[^}]*(padding|margin|display\s*:\s*(flex|grid))"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A page with columns or a width of its own isn't plain text, so it isn't held to the column for that.
    static func wide(_ page: String) -> Bool {
        page.range(of: #"[{;\s"'](display\s*:\s*(inline-)?(flex|grid)|max-width\s*:\s*(?!100%))|\d[dls]?v[wh]\s*[;}),"']|<canvas\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The same page for a public link. It keeps the app's rules, so it can't load or send anything elsewhere.
    static func published(_ html: String) -> String {
        var page = String(decoding: page(Data(html.utf8)), as: UTF8.self)
        if let head = page.range(of: "</style>") {
            let own = page[..<head.upperBound].replacingOccurrences(of: scheme + ":", with: "'self'")
                .replacingOccurrences(of: "width=device-width,initial-scale=1",
                                      with: OCSlideDeck.count(html) == nil ? "width=device-width,initial-scale=1" : "width=1280")
            page.replaceSubrange(..<head.upperBound, with: own + "<meta name=\"robots\" content=\"noindex\">")
        }
        return page
    }

    static func url(_ path: String) -> URL? {
        OCArtifactPath.route("/", path: path).flatMap { URL(string: scheme + "://artifact" + $0) }
    }

    /// The artifact path a page asked for, when it is in the page's own folder.
    static func path(_ url: URL, entry: String) -> String? {
        guard url.scheme == scheme, url.host() == "artifact" else { return nil }
        let path = String(url.path(percentEncoded: false).dropFirst())
        guard let parts = OCArtifactPath.components(path),
              let folder = OCArtifactPath.components(entry)?.dropLast(),
              parts.count > folder.count, parts.starts(with: folder) else { return nil }
        return path
    }

    /// A frame inside an artifact shows its own documents and files, never a page from elsewhere.
    /// Only the artifact's own documents can create blob and data documents in this web view.
    static func allowsFrame(_ url: URL, entry: String) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == OCArtifactSandbox.scheme { return path(url, entry: entry) != nil }
        if scheme == "blob" || scheme == "data" { return true }
        guard scheme == "about" else { return false }
        let about = url.absoluteString.lowercased().split(separator: "#", maxSplits: 1).first.map(String.init)
        return about == "about:blank" || about == "about:srcdoc"
    }

    static func isPage(_ path: String) -> Bool {
        ["html", "htm", "svg"].contains((path as NSString).pathExtension.lowercased())
    }

    static func contentType(_ path: String) -> String {
        if isPage(path), !path.lowercased().hasSuffix(".svg") { return "text/html; charset=utf-8" }
        let suffix = (path as NSString).pathExtension
        // WebKit plays WAV files with its platform MIME type, but browsers may reject it in a data URL.
        if suffix.lowercased() == "wav" { return "audio/wav" }
        let type = UTType(filenameExtension: suffix)
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        return type?.conforms(to: .text) == true ? mime + "; charset=utf-8" : mime
    }

    /// The bytes a Range header asks for. A malformed or multi-part range is ignored like a full response.
    enum ByteRange: Equatable {
        case full
        case partial(start: Int, end: Int)
        case unsatisfiable
    }

    static func byteRange(_ header: String?, length: Int) -> ByteRange {
        guard let header else { return .full }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes=") else { return .full }
        let list = value.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
        guard !list.contains(","), let dash = list.firstIndex(of: "-") else { return .full }
        let first = list[..<dash].trimmingCharacters(in: .whitespaces)
        let second = list[list.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = Int(second), suffix > 0 else { return .full }
            guard length > 0 else { return .unsatisfiable }
            return .partial(start: max(0, length - suffix), end: length - 1)
        }
        guard let start = Int(first), start >= 0 else { return .full }
        if second.isEmpty {
            guard start < length else { return .unsatisfiable }
            return .partial(start: start, end: length - 1)
        }
        guard let end = Int(second), end >= start else { return .full }
        guard start < length else { return .unsatisfiable }
        return .partial(start: start, end: min(end, length - 1))
    }

    /// The picture inside an SVG that only wraps and crops it, as the house paintings do. WebKit sometimes draws such an
    /// SVG without its picture (WebKit bug 39059), so the page gets the picture itself.
    static func unwrapped(_ svg: Data) -> Data? {
        let wrapper = #/\s*<svg xmlns="[^"<>]*" viewBox="(\d+) (\d+) (\d+) (\d+)" preserveAspectRatio="[^"<>]*"><image width="(\d+)" height="(\d+)"( transform="matrix\(-1 0 0 1 \d+ 0\)")? href="data:image/(?:webp|png|jpeg);base64,([A-Za-z0-9+/=]+)"/></svg>\s*/#
        guard svg.count < 4 * 1_024 * 1_024, let match = String(decoding: svg, as: UTF8.self).wholeMatch(of: wrapper)?.output,
              let x = Int(match.1), let y = Int(match.2), let width = Int(match.3), let height = Int(match.4),
              let bytes = Data(base64Encoded: String(match.8)),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              String(image.width) == match.5, String(image.height) == match.6,
              x <= image.width, y <= image.height, width <= image.width - x, height <= image.height - y,
              let part = image.cropping(to: CGRect(x: match.7 == nil ? x : image.width - x - width, y: y,
                                                   width: width, height: height)) else { return nil }
        let picture = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(picture, UTType.png.identifier as CFString, 1, nil) else { return nil }
        // Half of the paintings are shown mirrored.
        let turned = match.7 == nil ? part : flipped(part)
        guard let turned else { return nil }
        CGImageDestinationAddImage(file, turned, nil)
        return CGImageDestinationFinalize(file) ? picture as Data : nil
    }

    private static func flipped(_ image: CGImage) -> CGImage? {
        guard let space = image.colorSpace,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: CGFloat(image.width), y: 0)
        context.scaleBy(x: -1, y: 1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

final class OCPageView: WKWebView {
    #if os(macOS)
    /// A web page keeps the scroll wheel to itself. In a reply the conversation should get it.
    var passesScrolls = false

    override func scrollWheel(with event: NSEvent) {
        if passesScrolls { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
    #endif
    #if os(iOS)
    var safeAreaChanged: (() -> Void)?
    // Cleared by the edge recognizer for each new touch. No answer gives the web page priority.
    var edgeTouchMovesSideways: Bool?

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        safeAreaChanged?()
    }
    #endif
}

/// A working page from an artifact, or one slide of a deck.
struct OCArtifactPage: OCArtifactRepresentable {
    let path: String
    let html: Data
    let read: OCArtifactRead
    /// A relative page the reader followed inside the same artifact.
    var startAt: String?
    /// The slide to show, when the page is a deck.
    var slide: Int?
    var onLink: ((URL) -> Void)?
    var onReady: ((WKWebView) -> Void)?
    var onFailure: (() -> Void)?
    /// The page has begun to show. Until then the view is empty.
    var onStart: (() -> Void)?
    /// A review cannot approve the previous layout during a main-frame navigation.
    var onNavigating: ((Bool) -> Void)?
    /// The app's colors, for a drawing or a small piece in a reply.
    var style: OCPageStyle?
    /// Off when the page shows whole and the conversation around it scrolls.
    var scrolls = true
    /// Tells how tall the page wants to be, now and whenever that changes.
    var onHeight: ((CGFloat) -> Void)?
    /// The comments on the page, when it can have any.
    var marks: OCPageMarks?
    /// With the file it happened in, because a page can lead to another one.
    var onMark: ((OCPageMark, String) -> Void)?
    /// Where to go back to, when this page takes the place of an older one.
    var resume: OCPageResume?
    /// Only the main file of an opened, local published page can keep answers.
    var answers: OCArtifactAnswers?
    var pageState: OCArtifactPageState?
    /// Bottom room kept clear for a floating bar, without resizing the page.
    var bottomInset: CGFloat = 0
    /// Pauses this page when the app closes it, leaves the screen or starts voice. Tests supply their own.
    var playback: OCArtifactPlayback?

    private static let heightName = "unboundHeight"
    private static let linkName = "unboundLink"
    /// A link tapped inside a frame reaches the app as one in the page does.
    private static let linkScript = """
    (() => {
      if (window === window.top) return;
      addEventListener('click', event => {
        if (event.button !== 0 || event.defaultPrevented) return;
        const target = event.target;
        const anchor = target && target.closest ? target.closest('a[href]') : null;
        if (!anchor) return;
        let url;
        try { url = new URL(anchor.href, document.baseURI); } catch { return; }
        if (url.protocol !== 'https:' || !url.hostname) return;
        event.preventDefault();
        webkit.messageHandlers.\(linkName).postMessage(url.href);
      });
    })();
    """
    /// Runs apart from the page's own code, which can't reach it.
    static let heightScript = """
    (() => {
      const root = document.documentElement;
      let last = 0, grown = 0, width = 0, rising = true, turned = 0, turnedAt = 0;
      const send = () => {
        const height = Math.ceil(root.getBoundingClientRect().height);
        if (innerWidth !== width) { width = innerWidth; turned = 0; }
        if (last && height !== last && height > last !== rising) {
          rising = !rising;
          turned = performance.now() - turnedAt < 1000 ? turned + 1 : 1;
          turnedAt = performance.now();
        }
        // A page can look different in a low panel, and so change its own height back and forth forever,
        // also with a script of its own, which counts as a change of the page.
        // The taller look stays, because nothing is cut off in it. After a second of quiet, a change is a new one.
        if (turned > 3 && height < last) {
          const still = performance.now() - turnedAt < 1000;
          turnedAt = performance.now();
          if (still) return;
          turned = 0;
        }
        // A part that is taller than the page by design would grow with it forever.
        grown = height > last && innerHeight === last ? grown + 1 : 0;
        if (grown > 2) return;
        last = height;
        webkit.messageHandlers.\(heightName).postMessage(height);
      };
      const changed = () => { grown = 0; };
      new MutationObserver(changed).observe(root, { subtree: true, childList: true, characterData: true, attributes: true });
      for (const event of ['input', 'click', 'keydown']) addEventListener(event, changed, true);
      new ResizeObserver(send).observe(root);
      send();
    })();
    """

    #if os(iOS)
    private static let edgeTouchName = "unboundEdgeTouch"
    /// Only tell the host whether the touched element or an ancestor needs horizontal gestures.
    private static let edgeTouchScript = """
    addEventListener('touchstart', event => {
      if (!event.isTrusted || event.touches.length !== 1) return;
      let sideways = false;
      for (const element of event.composedPath()) {
        if (!(element instanceof Element)) continue;
        const style = getComputedStyle(element);
        if (element.matches('input[type="range"], audio[controls], video[controls]') ||
            style.touchAction === 'none' || style.touchAction.split(' ').some(value =>
              value === 'pan-x' || value === 'pan-left' || value === 'pan-right') ||
            (/^(auto|scroll)$/.test(style.overflowX) && element.scrollWidth > element.clientWidth + 1)) {
          sideways = true;
          break;
        }
      }
      webkit.messageHandlers.\(edgeTouchName).postMessage(sideways);
    }, { capture: true, passive: true });
    """

    /// Let explicitly started media behave like playback without changing the host app's audio session.
    /// While the app is holding pages for voice, the page keeps its session unchanged.
    private static let playbackSession = """
    (() => {
      const state = window.__unboundArtifactAudio = { blocked: false };
      const choosePlayback = () => {
        if (state.blocked || !navigator.audioSession) return;
        try { navigator.audioSession.type = 'playback'; } catch {}
      };
      addEventListener('click', event => {
        if (event.isTrusted) choosePlayback();
      }, true);
      addEventListener('play', () => {
        if (navigator.userActivation?.hasBeenActive) choosePlayback();
      }, true);
    })();
    """
    #endif

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeWebView(_ coordinator: Coordinator, sceneActive: Bool = true) -> OCPageView {
        let config = WKWebViewConfiguration()
        // macOS otherwise lets an artifact start sound as soon as its page loads.
        // Preserve each platform's existing policy for silent video.
        config.mediaTypesRequiringUserActionForPlayback.insert(.audio)
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(coordinator, forURLScheme: OCArtifactSandbox.scheme)
        let scripts = config.userContentController
        #if os(iOS)
        scripts.addUserScript(WKUserScript(source: Self.playbackSession, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .defaultClient))
        scripts.add(coordinator, contentWorld: .defaultClient, name: Self.edgeTouchName)
        scripts.addUserScript(WKUserScript(source: Self.edgeTouchScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: .defaultClient))
        #endif
        scripts.addUserScript(WKUserScript(source: OCArtifactSandbox.withoutPeerConnections,
                                           injectionTime: .atDocumentStart, forMainFrameOnly: false))
        scripts.add(coordinator, contentWorld: .defaultClient, name: Self.linkName)
        scripts.addUserScript(WKUserScript(source: Self.linkScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .defaultClient))
        if slide != nil {
            scripts.addUserScript(WKUserScript(source: OCSlideDeck.script, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: .defaultClient))
        }
        if let style { config.defaultWebpagePreferences.allowsContentJavaScript = style.runs }
        if onHeight != nil {
            scripts.add(coordinator, contentWorld: .defaultClient, name: Self.heightName)
            scripts.addUserScript(WKUserScript(source: Self.heightScript, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: .defaultClient))
        }
        if marks != nil { coordinator.installMarks(in: scripts) }
        if answers != nil || pageState != nil {
            scripts.addScriptMessageHandler(coordinator, contentWorld: .page, name: OCArtifactAnswers.bridgeName)
        }
        let view = OCPageView(frame: .zero, configuration: config)
        (playback ?? .shared).register(view, sceneActive: sceneActive)
        setScrolling(view)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        #if os(iOS)
        view.safeAreaChanged = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.applyBottomInset(in: view)
        }
        if slide != nil {
            view.scrollView.isScrollEnabled = false
            view.scrollView.contentInsetAdjustmentBehavior = .never
        }
        #endif
        Task { @MainActor [weak view, weak coordinator, path] in
            let rules = await OCArtifactSandbox.rules()
            guard let view, let coordinator, view.navigationDelegate === coordinator else { return }
            // Fail closed if the restriction cannot be installed.
            guard let rules, let url = OCArtifactSandbox.url(path) else {
                coordinator.fail()
                return
            }
            view.configuration.userContentController.add(rules)
            coordinator.open(view, entry: url)
        }
        return view
    }

    private func setScrolling(_ view: OCPageView) {
        #if os(macOS)
        // Slides never scroll, whatever holds them.
        view.passesScrolls = !scrolls || slide != nil
        #else
        // Slides never scroll, whatever holds them.
        if slide == nil { view.scrollView.isScrollEnabled = scrolls }
        #endif
    }

    private func update(_ view: OCPageView, _ coordinator: Coordinator) {
        let slideChanged = coordinator.page.slide != slide
        let styleChanged = coordinator.page.style != style
        let marksChanged = coordinator.page.marks != marks
        coordinator.page = self
        setScrolling(view)
        coordinator.applyBottomInset(in: view)
        if styleChanged { coordinator.showColors(in: view) }
        if slideChanged { coordinator.showSlide(in: view) }
        if slideChanged || marksChanged { coordinator.showMarks(in: view) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler,
                                         WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        var page: OCArtifactPage
        private var loaded = false
        private var lastLoadedURL: URL?
        private var failed = false
        private var restarts = RestartLimit()
        private var resumed = false
        private var lastScroll: (path: String, offset: Double)?
        private var recovering = false
        private var tryingLinkedPage = false
        private var hasMarkScript = false
        private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]
        private var media: (path: String, data: Data)?
        private let stateGeneration: UUID?
        private let stateEntry: String

        init(_ page: OCArtifactPage) {
            self.page = page
            stateGeneration = page.pageState?.generation
            stateEntry = page.path
        }

        func open(_ view: WKWebView, entry: URL) {
            if let startAt = page.startAt, let linked = OCArtifactSandbox.url(startAt), linked != entry,
               OCArtifactSandbox.path(linked, entry: page.path) != nil {
                tryingLinkedPage = true
                if view.load(URLRequest(url: linked)) != nil { return }
                tryingLinkedPage = false
                resumed = true
            }
            if view.load(URLRequest(url: entry)) == nil { fail() }
        }

        /// The page's closures can hold the view that holds this coordinator, so a closed page lets go of them.
        func end(_ view: WKWebView) {
            (page.playback ?? .shared).close(view)
            view.navigationDelegate = nil
            view.stopLoading()
            view.configuration.userContentController.removeAllScriptMessageHandlers()
            for read in reads.values { read.cancel() }
            media = nil
            (page.onLink, page.onReady, page.onStart, page.onFailure) = (nil, nil, nil, nil)
            page.onNavigating = nil
            (page.onHeight, page.onMark) = (nil, nil)
            page.answers = nil
            page.pageState = nil
        }

        private func path(in view: WKWebView?) -> String {
            view?.url.flatMap { OCArtifactSandbox.path($0, entry: page.path) } ?? page.path
        }

        func showMarks(in view: WKWebView) {
            guard loaded else { return }
            if let marks = page.marks {
                let call = marks.on(path(in: view)).call
                if hasMarkScript {
                    view.evaluateJavaScript(call, in: nil, in: .defaultClient)
                } else {
                    // Feedback can arrive after the first page load. No extra bridge
                    // or script is needed for a page that never shows marks.
                    installMarks(in: view.configuration.userContentController)
                    view.evaluateJavaScript(OCPageMarks.script + ";\n" + call, in: nil, in: .defaultClient)
                }
            } else if hasMarkScript {
                let empty = OCPageMarks(picking: false, marks: [], line: "", ink: "")
                view.evaluateJavaScript(empty.call, in: nil, in: .defaultClient)
            }
        }

        func installMarks(in scripts: WKUserContentController) {
            hasMarkScript = true
            scripts.add(self, contentWorld: .defaultClient, name: OCPageMarks.name)
            scripts.addUserScript(WKUserScript(source: OCPageMarks.script, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: .defaultClient))
        }

        func showSlide(in view: WKWebView) {
            guard loaded, let slide = page.slide else { return }
            view.evaluateJavaScript("unboundShow(\(slide)); null", in: nil, in: .defaultClient)
        }

        func showColors(in view: WKWebView) {
            guard loaded, let style = page.style else { return }
            view.evaluateJavaScript(style.script, in: nil, in: .defaultClient)
        }

        /// Keep the end of the page clear of a floating bar without changing its viewport height.
        func applyBottomInset(in view: WKWebView) {
            guard loaded else { return }
            #if os(iOS)
            let system = view.safeAreaInsets.bottom
            #else
            let system: CGFloat = 0
            #endif
            let points = page.bottomInset > 0 ? page.bottomInset + system : 0
            let js = """
            (() => {
              const root = document.documentElement;
              if (!root) return;
              const px = \(Double(points));
              if (!root.__unboundBasePadding) {
                root.__unboundBasePadding = {
                  inline: root.style.getPropertyValue('padding-bottom'),
                  priority: root.style.getPropertyPriority('padding-bottom'),
                  computed: getComputedStyle(root).paddingBottom,
                };
              }
              const base = root.__unboundBasePadding;
              root.style.setProperty('--unbound-safe-bottom', px + 'px');
              if (px > 0) {
                const authored = base.inline || base.computed;
                const value = !authored || parseFloat(authored) === 0
                  ? px + 'px' : 'calc(' + authored + ' + ' + px + 'px)';
                root.style.setProperty('padding-bottom', value, base.priority);
              } else if (base.inline) {
                root.style.setProperty('padding-bottom', base.inline, base.priority);
              } else {
                root.style.removeProperty('padding-bottom');
              }
            })();
            """
            view.evaluateJavaScript(js, in: nil, in: .defaultClient)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == OCArtifactPage.linkName {
                guard !message.frameInfo.isMainFrame, let text = message.body as? String,
                      let url = URL(string: text), url.scheme == "https", url.host() != nil else { return }
                page.onLink?(url)
                return
            }
            guard message.frameInfo.isMainFrame else { return }
            #if os(iOS)
            if message.name == OCArtifactPage.edgeTouchName {
                (message.webView as? OCPageView)?.edgeTouchMovesSideways = message.body as? Bool
                return
            }
            #endif
            if message.name == OCPageMarks.name {
                if let mark = OCPageMark(message.body) {
                    let path = path(in: message.webView)
                    if case .scroll(let offset) = mark { lastScroll = (path, offset) }
                    page.onMark?(mark, path)
                }
                return
            }
            guard let height = (message.body as? NSNumber)?.doubleValue, height.isFinite, height > 0 else { return }
            page.onHeight?(min(CGFloat(height), 20_000))
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            guard message.name == OCArtifactAnswers.bridgeName, message.frameInfo.isMainFrame,
                  let url = message.frameInfo.request.url, let viewing = message.webView?.url,
                  OCArtifactSandbox.path(url, entry: page.path) == page.path,
                  OCArtifactSandbox.path(viewing, entry: page.path) == page.path else {
                replyHandler(nil, "Saved data is not available in this view.")
                return
            }
            if let body = message.body as? [String: Any] {
                guard let state = page.pageState, let stateGeneration, page.path == stateEntry,
                      let request = OCArtifactPageState.Request(body) else {
                    replyHandler(nil, "Workspace state is not available for this request.")
                    return
                }
                state.receive(request, generation: stateGeneration) { result in
                    switch result {
                    case .success(.loaded(let json)): replyHandler(json, nil)
                    case .success(.saved): replyHandler(true, nil)
                    case .failure(let error as OCError):
                        replyHandler(nil, error.localizedDescription)
                    case .failure:
                        // File errors can contain private paths.
                        replyHandler(nil, "Could not read or keep this workspace on the device.")
                    }
                }
                return
            }
            guard let answers = page.answers else {
                replyHandler(nil, "Answers are not available in this view.")
                return
            }
            do { replyHandler(try answers.handle(message.body), nil) }
            catch { replyHandler(nil, "Could not keep these artifact answers.") }
        }

        // MARK: Files

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let id = ObjectIdentifier(task)
            let page = page
            reads[id] = Task { @MainActor [weak self] in
                do {
                    let method = task.request.httpMethod ?? "GET"
                    guard method == "GET" || method == "HEAD", let url = task.request.url,
                          let path = OCArtifactSandbox.path(url, entry: page.path) else { throw URLError(.fileDoesNotExist) }
                    var type = OCArtifactSandbox.contentType(path)
                    var data = page.html
                    if path != page.path {
                        // A media player asks for a file in many small ranges; keep the one file it is reading.
                        if (type.hasPrefix("video/") || type.hasPrefix("audio/")), let media = self?.media, media.path == path {
                            data = media.data
                        } else {
                            data = try await page.read(path)
                            if type.hasPrefix("video/") || type.hasPrefix("audio/") { self?.media = (path, data) }
                        }
                    }
                    if path == page.path || type.hasPrefix("text/html") {
                        data = OCArtifactSandbox.page(data, style: page.style)
                    } else if type.hasPrefix("image/svg"),
                              let picture = await Task.detached(operation: { [data] in OCArtifactSandbox.unwrapped(data) }).value {
                        (data, type) = (picture, "image/png")
                    }
                    // An SVG opened as a page sits inside one, so the same policy covers it.
                    var status = 200
                    var body = data
                    var headers = ["Content-Type": path == page.path ? "text/html; charset=utf-8" : type,
                                   "Accept-Ranges": "bytes",
                                   "Content-Security-Policy": OCArtifactSandbox.policy]
                    switch OCArtifactSandbox.byteRange(task.request.value(forHTTPHeaderField: "Range"), length: data.count) {
                    case .full:
                        headers["Content-Length"] = String(data.count)
                    case .partial(let start, let end):
                        status = 206
                        body = data.subdata(in: start..<(end + 1))
                        headers["Content-Length"] = String(body.count)
                        headers["Content-Range"] = "bytes \(start)-\(end)/\(data.count)"
                    case .unsatisfiable:
                        status = 416
                        body = Data()
                        headers["Content-Length"] = "0"
                        headers["Content-Range"] = "bytes */\(data.count)"
                    }
                    guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                         headerFields: headers) else { throw URLError(.badServerResponse) }
                    // WebKit raises an exception if a stopped request is answered.
                    guard self?.reads.removeValue(forKey: id) != nil else { return }
                    task.didReceive(response)
                    if method != "HEAD" { task.didReceive(body) }
                    task.didFinish()
                } catch {
                    guard self?.reads.removeValue(forKey: id) != nil else { return }
                    // A failed download names the server, and the page must not learn it.
                    task.didFailWithError(URLError(.fileDoesNotExist))
                }
            }
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
            reads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
        }

        // MARK: Navigation

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if let frame = action.targetFrame {
                if frame.isMainFrame {
                    if url.scheme == OCArtifactSandbox.scheme { return .allow }
                } else if OCArtifactSandbox.allowsFrame(url, entry: page.path) {
                    return .allow
                }
            }
            if action.navigationType == .linkActivated, url.scheme == "https", url.host() != nil { page.onLink?(url) }
            return .cancel
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            page.onNavigating?(false)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            (page.playback ?? .shared).pageLoaded(webView)
            page.onStart?()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !failed else { return }
            if let url = webView.url, OCArtifactSandbox.path(url, entry: page.path) != nil { lastLoadedURL = url }
            loaded = true
            tryingLinkedPage = false
            restarts.didFinish(at: .now)
            (page.playback ?? .shared).pageLoaded(webView)
            showSlide(in: webView)
            // The colors can change while the page loads.
            showColors(in: webView)
            applyBottomInset(in: webView)
            showMarks(in: webView)
            var resume = page.resume
            if recovering, let lastScroll, lastScroll.path == path(in: webView) {
                // A replacement process has no scroll history. Do not replay the highlights.
                resume = OCPageResume(scroll: lastScroll.offset, tint: "")
            }
            recovering = false
            if page.marks != nil, let resume, !resumed {
                resumed = true
                webView.evaluateJavaScript(resume.call, in: nil, in: .defaultClient)
            }
            page.onReady?(webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            // A blocked link or a stopped load leaves a page that already shows as it is.
            let code = error as NSError
            if (error as? URLError)?.code != .cancelled { page.onNavigating?(true) }
            guard !loaded, (error as? URLError)?.code != .cancelled,
                  !(code.domain == "WebKitErrorDomain" && code.code == 102) else { return }
            if tryingLinkedPage {
                tryingLinkedPage = false
                resumed = true
                if let entry = OCArtifactSandbox.url(page.path), webView.load(URLRequest(url: entry)) != nil { return }
            }
            fail()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFail: navigation, withError: error)
        }

        func fail() {
            guard !failed, let onFailure = page.onFailure else { return }
            failed = true
            loaded = false
            onFailure()
        }

        /// The system can end a page that waited in the background.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            loaded = false
            page.onNavigating?(false)
            guard !failed else { return }
            guard let url = lastLoadedURL ?? OCArtifactSandbox.url(page.path),
                  restarts.take(at: .now) else { fail(); return }
            (recovering, resumed) = (true, false)
            if webView.load(URLRequest(url: url)) == nil { fail() }
        }

        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
    }

    struct RestartLimit {
        private var attempts = 0
        private var finished: Date?

        mutating func didFinish(at now: Date) { finished = now }

        mutating func take(at now: Date) -> Bool {
            // A load that stayed healthy restores the budget once.
            if let finished, now.timeIntervalSince(finished) > 10 { attempts = 0 }
            finished = nil
            guard attempts < 2 else { return false }
            attempts += 1
            return true
        }
    }

    #if os(macOS)
    func makeNSView(context: Context) -> OCPageView {
        makeWebView(context.coordinator, sceneActive: context.environment.scenePhase == .active)
    }
    func updateNSView(_ view: OCPageView, context: Context) {
        (playback ?? .shared).sceneChanged(view, active: context.environment.scenePhase == .active)
        update(view, context.coordinator)
    }
    static func dismantleNSView(_ view: OCPageView, coordinator: Coordinator) { coordinator.end(view) }
    #else
    func makeUIView(context: Context) -> OCPageView {
        makeWebView(context.coordinator, sceneActive: context.environment.scenePhase == .active)
    }
    func updateUIView(_ view: OCPageView, context: Context) {
        (playback ?? .shared).sceneChanged(view, active: context.environment.scenePhase == .active)
        update(view, context.coordinator)
    }
    static func dismantleUIView(_ view: OCPageView, coordinator: Coordinator) { coordinator.end(view) }
    #endif
}
