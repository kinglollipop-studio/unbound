import ImageIO
import Observation
import SwiftUI
import WebKit

/// The live picture of the server's Chrome. The page comes from the server's own private address and gets only the
/// picture's key, never the app's OpenCode sign-in.
struct OCServerChromeSurface: TerminalPlatformView {
    let display: OCServerChromeDisplay
    let page: URL

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { display.makeView(page) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { coordinator.display.remove(view) }
    #else
    func makeUIView(context: Context) -> OCServerChromeHolder { display.makeView(page) }
    func updateUIView(_ view: OCServerChromeHolder, context: Context) {}
    static func dismantleUIView(_ view: OCServerChromeHolder, coordinator: Coordinator) { coordinator.display.remove(view.web) }
    #endif

    @MainActor final class Coordinator {
        let display: OCServerChromeDisplay
        init(_ display: OCServerChromeDisplay) { self.display = display }
    }

    func makeCoordinator() -> Coordinator { Coordinator(display) }
}

@MainActor @Observable
final class OCServerChromeDisplay: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum Link: Equatable { case opening, live, lost }
    enum Picture: Equatable { case waiting, ready, unavailable }

    private(set) var link = Link.opening
    private(set) var picture = Picture.waiting
    let control: Bool
    let screen: OCServerScreen
    private let checksPicture: Bool
    private let onSnapshot: ((CGImage) -> Void)?
    @ObservationIgnored private weak var web: WKWebView?
    @ObservationIgnored private var initialPage: URL?
    @ObservationIgnored private var pictureTimeout: Task<Void, Never>?
    @ObservationIgnored private var pictureGeneration = UUID()
    private static let snapshotLimit = 960

    #if os(iOS)
    private(set) var typing = false
    /// The page slides its picture above the keyboard itself. An older one has to be made smaller instead.
    private(set) var covers = false
    /// The keyboard came by itself after a tap in a field, so it also leaves by itself.
    @ObservationIgnored private var cameByItself = false
    /// The on-screen Control and Alt keys apply to the next key only.
    var armed: Set<Held> = []
    @ObservationIgnored private weak var keyboard: OCTerminalKeyboardInput?
    #endif

    /// Keys held down with another one, by the names that the page uses.
    enum Held: String { case ctrl, alt, shift }

    init(control: Bool, screen: OCServerScreen = .chrome, watchPicture: Bool = false,
         onSnapshot: ((CGImage) -> Void)? = nil) {
        self.control = control
        self.screen = screen
        checksPicture = watchPicture && !control
        self.onSnapshot = onSnapshot
    }

    private func makeWeb(_ page: URL, _ web: (WKWebViewConfiguration) -> WKWebView) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(self, name: "serverChrome")
        #if os(iOS)
        // The desktop needs one finger to move windows, and its page zooms and moves the picture itself.
        if control, screen == .chrome {
            config.userContentController.addUserScript(
                WKUserScript(source: Self.scrollWithOneFinger, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        #endif
        let web = web(config)
        web.navigationDelegate = self
        web.allowsLinkPreview = false
        web.allowsBackForwardNavigationGestures = false
        self.web = web
        link = .opening
        resetPicture()
        initialPage = page
        web.load(URLRequest(url: page, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        return web
    }

    #if os(macOS)
    func makeView(_ page: URL) -> WKWebView {
        let web = makeWeb(page) { OCServerChromeWebView(frame: .zero, configuration: $0) }
        // Chrome is drawn at twice the size, so half zoom makes it sharp and the right size.
        if control { web.pageZoom = 0.5 }
        (web as? OCServerChromeWebView)?.command = { [weak self] in self?.command($0) ?? false }
        return web
    }

    /// The Mac's Command shortcuts mean Control in a Chrome on Linux.
    private func command(_ letter: String) -> Bool {
        guard control, link == .live else { return false }
        if letter == "v" {
            if let text = NSPasteboard.general.string(forType: .string) { type(text) }
            return true
        }
        guard ["a", "c", "f", "l", "r", "t", "x", "z"].contains(letter) else { return false }
        type(letter, held: [.ctrl])
        return true
    }
    #else
    func makeView(_ page: URL) -> OCServerChromeHolder {
        let web = makeWeb(page) { WKWebView(frame: .zero, configuration: $0) }
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        // Chrome is drawn at twice the size, so half zoom makes it sharp and the right size.
        let holder = OCServerChromeHolder(web: web, zoom: control ? 0.5 : 1)
        if control {
            let input = OCTerminalKeyboardInput()
            input.onFocus = { [weak self] in
                self?.typing = $0
                if !$0 { self?.cameByItself = false }
            }
            input.onInput = { [weak self] in self?.typed($0) }
            input.onKey = { [weak self] in self?.pressed($0) }
            input.onPaste = { [weak self] in self?.type($0) }
            input.onCopy = { [weak self] in self?.type("c", held: [.ctrl]) }
            holder.addSubview(input)
            keyboard = input
        }
        return holder
    }

    func showKeyboard(_ shown: Bool) {
        cameByItself = false
        if shown { keyboard?.becomeFirstResponder() } else { keyboard?.resignFirstResponder() }
    }

    /// The owner tapped something in Chrome, and it takes text or it doesn't.
    private func tapped(field: Bool) {
        if field, !typing {
            keyboard?.becomeFirstResponder()
            cameByItself = true
        } else if !field, typing, cameByItself {
            keyboard?.resignFirstResponder()
        }
    }

    /// The part of the picture that the keyboard hides, in points.
    func cover(_ height: CGFloat) {
        guard covers else { return }
        // The page is laid out at twice the size.
        web?.callAsyncJavaScript("window.serverChrome.cover(height)", arguments: ["height": Double(height * 2)],
                                 in: nil, in: .page, completionHandler: nil)
    }

    private func takeArmed() -> [Held] {
        defer { armed = [] }
        return armed.sorted { $0.rawValue < $1.rawValue }
    }

    private func typed(_ text: String) {
        switch text {
        case "\r": press("Enter", held: takeArmed())
        case "\u{7f}": press("Backspace", held: takeArmed())
        default: type(text, held: text.count == 1 ? takeArmed() : [])
        }
    }

    private func pressed(_ key: OCTerminalHardwareKey) {
        var held = takeArmed()
        if key.modifiers.contains(.control) || key.modifiers.contains(.command) { held.append(.ctrl) }
        if key.modifiers.contains(.alternate) { held.append(.alt) }
        if key.modifiers.contains(.shift) { held.append(.shift) }
        if key.key.count == 1 { type(key.key.lowercased(), held: held) } else { press(key.key, held: held) }
    }

    /// A key from the row above the keyboard.
    func tap(_ key: OCTerminalHardwareKey.Named) { press(key.rawValue, held: takeArmed()) }
    #endif

    /// For a server whose page doesn't handle the fingers itself. noVNC drags the mouse with one finger and scrolls with two. A phone scrolls with one.
    /// Half the distance, because each of its steps moves Chrome much further than the finger.
    /// A newer page, the one that has `cover`, scrolls by itself and only drags after a finger was held, so its drags stay.
    static let scrollWithOneFinger = """
    (() => {
      const from = {}
      for (const kind of ["gesturestart", "gesturemove", "gestureend"]) {
        document.addEventListener(kind, (event) => {
          const detail = event.detail
          if (detail?.type !== "drag" || window.serverChrome?.cover) return
          event.stopImmediatePropagation()
          if (kind === "gesturestart") Object.assign(from, { x: detail.clientX, y: detail.clientY })
          event.target.dispatchEvent(new CustomEvent(kind, { bubbles: true, detail: {
            type: "twodrag", clientX: from.x, clientY: from.y,
            magnitudeX: (detail.clientX - from.x) / 2, magnitudeY: (detail.clientY - from.y) / 2 } }))
        }, true)
      }
    })()
    """

    /// The server reports a VNC connection before it paints. The visible noVNC canvas is transparent until
    /// framebuffer pixels arrive, even though the page already has a background. Black pixels count too.
    static let readPicture = """
    (() => {
      const sample = document.createElement("canvas")
      sample.width = sample.height = 32
      const context = sample.getContext("2d", { willReadFrequently: true })
      return capture => {
        const canvas = document.querySelector("#screen canvas")
        if (!context || !canvas?.width || !canvas.height) return null
        context.clearRect(0, 0, sample.width, sample.height)
        context.drawImage(canvas, 0, 0, sample.width, sample.height)
        const pixels = context.getImageData(0, 0, sample.width, sample.height).data
        let painted = false
        for (let i = 3; i < pixels.length; i += 4) {
          if (pixels[i] !== 0) { painted = true; break }
        }
        if (!painted) return null
        if (!capture) return true
        try {
          const snapshot = document.createElement("canvas")
          const scale = Math.min(1, \(snapshotLimit) / Math.max(canvas.width, canvas.height))
          snapshot.width = Math.max(1, Math.floor(canvas.width * scale))
          snapshot.height = Math.max(1, Math.floor(canvas.height * scale))
          snapshot.getContext("2d").drawImage(canvas, 0, 0, snapshot.width, snapshot.height)
          return snapshot.toDataURL("image/jpeg", 0.82)
        } catch {
          // Capture is optional. The alpha probe already proved this frame.
          return true
        }
      }
    })()
    """

    static let probePicture = """
    (() => {
      const read = (\(readPicture))
      const deadline = performance.now() + 6000
      const probe = () => {
        if (document.documentElement.dataset.state === "disconnected" || performance.now() >= deadline) return
        const frame = read(capture)
        if (frame) {
          window.webkit?.messageHandlers?.serverChrome?.postMessage({
            state: "pictureReady", generation, snapshot: typeof frame === "string" ? frame : null
          })
          return
        }
        setTimeout(probe, 100)
      }
      probe()
    })()
    """

    /// Refresh the picture on demand before removing the view. A reply from a lost or replaced view is discarded.
    func captureSnapshot() async -> CGImage? {
        guard let web, link == .live, picture == .ready else { return nil }
        let generation = pictureGeneration
        let frame = try? await web.callAsyncJavaScript(
            """
            if (document.documentElement.dataset.state === "disconnected") return null
            return (\(Self.readPicture))(true)
            """, arguments: [:], in: nil, contentWorld: .page)
        guard !Task.isCancelled, self.web === web, pictureGeneration == generation,
              link == .live, picture == .ready else { return nil }
        return Self.snapshot(frame)
    }

    private static func snapshot(_ value: Any?) -> CGImage? {
        let prefix = "data:image/jpeg;base64,"
        guard let frame = value as? String, frame.utf8.count <= 1_500_000, frame.hasPrefix(prefix),
              let jpeg = Data(base64Encoded: String(frame.dropFirst(prefix.count))),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...snapshotLimit).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...snapshotLimit).contains(height)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func type(_ text: String, held: [Held] = []) {
        guard control, link == .live, !text.isEmpty else { return }
        call("window.serverChrome.type(value, held)", text, held)
    }

    private func press(_ key: String, held: [Held]) {
        guard control, link == .live else { return }
        call("window.serverChrome.key(value, held)", key, held)
    }

    /// Text goes to the page as an argument, never as part of a script.
    private func call(_ script: String, _ value: String, _ held: [Held]) {
        web?.callAsyncJavaScript(script, arguments: ["value": value, "held": held.map(\.rawValue)],
                                 in: nil, in: .page, completionHandler: nil)
    }

    func remove(_ closing: WKWebView) {
        closing.configuration.userContentController.removeScriptMessageHandler(forName: "serverChrome")
        closing.navigationDelegate = nil
        closing.stopLoading()
        if web === closing {
            web = nil
            resetPicture()
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame, let event = message.body as? [String: Any] else { return }
        switch event["state"] as? String {
        case "connected":
            // A lost Watch connection is replaced with a new view, not readmitted from its old framebuffer.
            guard !checksPicture || link != .lost else { return }
            #if os(iOS)
            covers = control && event["covers"] as? Bool == true
            #endif
            link = .live
            if let web { checkPicture(in: web) }
        case "disconnected":
            if let web { lose(web) }
        case "pictureReady":
            guard checksPicture, link == .live, picture == .waiting,
                  event["generation"] as? String == pictureGeneration.uuidString else { return }
            picture = .ready
            pictureTimeout?.cancel()
            pictureTimeout = nil
            if let onSnapshot, let frame = Self.snapshot(event["snapshot"]) { onSnapshot(frame) }
        default: break
        }
        #if os(iOS)
        if control, link == .live, let field = event["typing"] as? Bool { tapped(field: field) }
        #endif
        if control, let copied = event["copied"] as? String, !copied.isEmpty, copied.utf8.count <= 1_000_000 {
            TerminalDisplay.setClipboard(copied)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // The page is opened once. Everything the owner visits stays inside the picture.
        guard let page = initialPage, action.request.url == page, action.targetFrame?.isMainFrame == true else {
            decisionHandler(.cancel)
            return
        }
        initialPage = nil
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard (response.response as? HTTPURLResponse)?.statusCode == 200 else {
            lose(webView)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { lose(webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { lose(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { lose(webView) }

    /// A page that loaded without ever reporting a connection shouldn't spin forever.
    func timeOutOpening() async {
        guard link == .opening, let view = web else { return }
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled, link == .opening else { return }
        lose(view)
    }

    private func lose(_ view: WKWebView) {
        guard view === web else { return }
        link = .lost
        resetPicture()
    }

    private func checkPicture(in view: WKWebView) {
        guard checksPicture, picture == .waiting, pictureTimeout == nil else { return }
        let generation = pictureGeneration
        view.callAsyncJavaScript(Self.probePicture, arguments: ["generation": generation.uuidString, "capture": onSnapshot != nil],
                                 in: nil, in: .page, completionHandler: nil)
        // Bound the wait even if the web process never runs the probe.
        pictureTimeout = Task { [weak self, weak view] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, let view, view === self.web, self.pictureGeneration == generation,
                  self.link == .live, self.picture == .waiting else { return }
            self.picture = .unavailable
            self.pictureTimeout = nil
        }
    }

    private func resetPicture() {
        pictureGeneration = UUID()
        pictureTimeout?.cancel()
        pictureTimeout = nil
        if picture != .waiting { picture = .waiting }
    }
}

#if os(macOS)
private final class OCServerChromeWebView: WKWebView {
    var command: ((String) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only while Chrome itself has the keyboard, so the app's own fields keep their shortcuts.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self),
           let letter = event.charactersIgnoringModifiers?.lowercased(), command?(letter) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
#else
/// Lays the page out larger than its place and scales it down to fit.
final class OCServerChromeHolder: UIView {
    let web: WKWebView
    private let zoom: CGFloat

    init(web: WKWebView, zoom: CGFloat) {
        self.web = web
        self.zoom = zoom
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(web)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        web.transform = .identity
        web.bounds = CGRect(x: 0, y: 0, width: bounds.width / zoom, height: bounds.height / zoom)
        web.center = CGPoint(x: bounds.midX, y: bounds.midY)
        web.transform = CGAffineTransform(scaleX: zoom, y: zoom)
    }
}
#endif
