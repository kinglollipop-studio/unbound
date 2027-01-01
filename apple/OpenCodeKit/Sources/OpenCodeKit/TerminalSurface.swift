import Observation
import SwiftUI
import WebKit

#if os(macOS)
typealias TerminalPlatformView = NSViewRepresentable
#else
typealias TerminalPlatformView = UIViewRepresentable
#endif

/// The renderer has no network access or account information. Only the native
/// transport holds the socket. Terminal data is never evaluated as JavaScript.
struct TerminalSurface: TerminalPlatformView {
    let host: TerminalDisplay
    var closed: () -> Void = {}

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { host.makeView() }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #else
    func makeUIView(context: Context) -> WKWebView { host.makeView() }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #endif

    @MainActor final class Coordinator {
        let host: TerminalDisplay
        let closed: () -> Void
        init(host: TerminalDisplay, closed: @escaping () -> Void) {
            self.host = host
            self.closed = closed
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(host: host, closed: closed) }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { teardown(view, coordinator) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { teardown(view, coordinator) }

    private static func teardown(_ view: WKWebView, _ coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "terminal")
        view.navigationDelegate = nil
        view.stopLoading()
        if coordinator.host.remove(view) { coordinator.closed() }
    }
}

@MainActor @Observable
final class TerminalDisplay: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Appearance: Equatable {
        let size: Double
        let family: String
        let dark: Bool
        let background: String
        let foreground: String
        let cursor: String
    }

    /// Where the copy menu goes, in the display's own coordinates.
    struct SelectionMenu: Equatable {
        let top: Double
        let bottom: Double
    }

    enum Pinch: Equatable { case began, changed(Double), ended }

    private(set) var hasSelection = false
    private(set) var selectionMenu: SelectionMenu?
    /// The link the owner chose, or nil once they go back to the shell.
    @ObservationIgnored var openLink: ((URL?) -> Void)?
    @ObservationIgnored var pinch: ((Pinch) -> Void)?
    @ObservationIgnored private weak var view: WKWebView?
    /// Every view on screen, newest last. SwiftUI can briefly make a second one, for example
    /// while the app goes to the background.
    @ObservationIgnored private var views: [WKWebView] = []
    @ObservationIgnored var input: ((String) -> Void)?
    @ObservationIgnored var resize: ((Int, Int) -> Void)?
    @ObservationIgnored var ready: (() -> Void)?
    /// The display lost its contents. `ready` follows once it can show them again.
    @ObservationIgnored var emptied: (() -> Void)?
    private(set) var unavailable = false
    @ObservationIgnored private var initialURL: URL?
    @ObservationIgnored private var reloading = false
    @ObservationIgnored private var appearance: Appearance?
    private var webInputFocused = false
    #if os(iOS)
    private var keyboardInput: OCTerminalKeyboardInput? {
        view?.subviews.lazy.compactMap { $0 as? OCTerminalKeyboardInput }.first
    }
    private var nativeInputFocused = false
    @ObservationIgnored private(set) var inputEnabled = false
    var inputFocused: Bool { nativeInputFocused || webInputFocused }
    #endif

    func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(self, name: "terminal")
        let browser = WKWebView(frame: .zero, configuration: config)
        view = browser
        emptied?()
        browser.navigationDelegate = self
        browser.allowsLinkPreview = false
        browser.allowsBackForwardNavigationGestures = false
        #if os(iOS)
        browser.isOpaque = false
        browser.scrollView.isScrollEnabled = false
        browser.scrollView.contentInsetAdjustmentBehavior = .never
        let input = OCTerminalKeyboardInput()
        input.onFocus = { [weak self] focused in
            guard let self else { return }
            self.nativeInputFocused = focused
            self.view?.evaluateJavaScript(focused ? "window.shell.nativeFocus(true)" : "window.shell.nativeFocus(false)")
        }
        input.onInput = { [weak self] in self?.type($0) }
        input.onKey = { [weak self] in self?.sendKey($0) }
        input.onPaste = { [weak self] in self?.paste($0) }
        input.onCopy = { [weak self] in Task { _ = await self?.copy(.selection) } }
        input.onSelectAll = { [weak self] in self?.selectAll() }
        browser.addSubview(input)
        #endif
        views.append(browser)
        reload()
        return browser
    }

    /// Goes back to an earlier view that is still on screen. Returns true when none is left.
    func remove(_ closing: WKWebView) -> Bool {
        views.removeAll { $0 === closing }
        guard view == nil || view === closing else { return false }
        guard let remaining = views.last else { return true }
        view = remaining
        emptied?()
        reload()
        return false
    }

    static var pageURL: URL? { Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "Terminal") }

    func reload() {
        guard let view else { return }
        guard let url = Self.pageURL else {
            unavailable = true
            return
        }
        initialURL = url
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func allowsNavigation(for webView: WKWebView, url: URL?, isMainFrame: Bool) -> Bool {
        guard webView === view, let expected = initialURL, url == expected, isMainFrame else {
            return false
        }
        initialURL = nil
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(allowsNavigation(for: webView, url: action.request.url,
                                         isMainFrame: action.targetFrame?.isMainFrame == true) ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === view else { return }
        emptied?()
        // Recreate only the local display. Shell input is never replayed.
        guard !reloading else {
            unavailable = true
            return
        }
        reloading = true
        reload()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === view, (error as? URLError)?.code != .cancelled else { return }
        unavailable = true
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === view, (error as? URLError)?.code != .cancelled else { return }
        unavailable = true
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === view, message.frameInfo.isMainFrame,
              let event = message.body as? [String: Any] else { return }
        if event["ready"] as? Bool == true {
            reloading = false
            unavailable = false
            if let appearance { apply(appearance) }
            #if os(iOS)
            if nativeInputFocused { view?.evaluateJavaScript("window.shell.nativeFocus(true)") }
            #endif
            ready?()
        }
        if let focused = event["focused"] as? Bool { webInputFocused = focused }
        if let selected = event["selection"] as? Bool { hasSelection = selected }
        if let rows = event["rows"] as? Int, let cols = event["cols"] as? Int,
           (2...200).contains(rows), (2...400).contains(cols) { resize?(rows, cols) }
        if let data = event["data"] as? String, !data.isEmpty { input?(data) }
        if let shown = event["menu"] as? Bool {
            if shown, let top = event["top"] as? Double, let bottom = event["bottom"] as? Double {
                selectionMenu = .init(top: top, bottom: bottom)
            } else {
                selectionMenu = nil
            }
        }
        if event["data"] != nil || event["tap"] as? Bool == true || event["selection"] as? Bool == true { openLink?(nil) }
        if let link = event["link"] as? String, let url = Self.webAddress(link) { openLink?(url) }
        if let scale = event["pinch"] as? Double {
            pinch?(.changed(scale))
        } else if let phase = event["pinch"] as? String {
            pinch?(phase == "began" ? .began : .ended)
        }
        #if os(iOS)
        if event["tap"] as? Bool == true, inputEnabled { focusInput(true) }
        if event["haptic"] as? Bool == true { UISelectionFeedbackGenerator().selectionChanged() }
        #endif
    }

    /// Terminal output is untrusted, so only plain web addresses are offered.
    static func webAddress(_ link: String) -> URL? {
        guard link.utf8.count <= 8192, let url = URL(string: link), let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil,
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    func output(_ text: String) async throws {
        guard let view else { throw CancellationError() }
        _ = try await view.callAsyncJavaScript("return await window.shell.output(text)",
                                                arguments: ["text": text], in: nil, contentWorld: .page)
    }

    func setSize(_ size: OCPty.Size) async throws {
        guard let view else { return }
        _ = try await view.callAsyncJavaScript("window.shell.resize(rows, cols)",
                                               arguments: ["rows": size.rows, "cols": size.cols],
                                               in: nil, contentWorld: .page)
    }

    func reset(size: OCPty.Size? = nil) {
        hasSelection = false
        selectionMenu = nil
        webInputFocused = false
        #if os(iOS)
        inputEnabled = false
        #endif
        let size: Any = size.map { ["rows": $0.rows, "cols": $0.cols] } ?? NSNull()
        view?.callAsyncJavaScript("window.shell.reset(size)", arguments: ["size": size],
                                  in: nil, in: .page, completionHandler: nil)
    }

    func restore(_ text: String, size: OCPty.Size?) {
        reset(size: size)
        view?.callAsyncJavaScript("""
            await window.shell.output(text)
            window.shell.enable(false, false)
            """, arguments: ["text": text], in: nil, in: .page, completionHandler: nil)
    }

    /// Ignores typing while the shell is out of reach. The keyboard stays up for a quick reconnect.
    func pause() {
        webInputFocused = false
        #if os(iOS)
        inputEnabled = false
        controlArmed = false
        #endif
        view?.evaluateJavaScript("window.shell.pause()")
    }

    func clearSelection() { view?.evaluateJavaScript("window.shell.clearSelection()") }

    func enable(_ enabled: Bool, focus: Bool = false) {
        #if os(macOS)
        let focus = enabled && focus
        #else
        inputEnabled = enabled
        let focus = false
        #endif
        view?.callAsyncJavaScript("window.shell.enable(enabled, focus)",
                                  arguments: ["enabled": enabled, "focus": focus], in: nil,
                                  in: .page, completionHandler: nil)
        if !enabled {
            webInputFocused = false
            #if os(iOS)
            keyboardInput?.resignFirstResponder()
            #endif
        }
    }

    #if os(iOS)
    func focusInput(_ focused: Bool) {
        if focused {
            keyboardInput?.becomeFirstResponder()
        } else {
            view?.endEditing(true)
            view?.evaluateJavaScript("window.shell.blur()")
        }
    }

    /// The on-screen Control key applies to the next key only.
    var controlArmed = false

    private func type(_ text: String) {
        if controlArmed {
            controlArmed = false
            if text.count == 1, let key = OCTerminalHardwareKey(character: text, modifiers: .control) {
                sendKey(key)
                return
            }
        }
        insert(text)
    }

    func press(_ key: OCTerminalHardwareKey.Named) {
        let modifiers: UIKeyModifierFlags = controlArmed ? .control : []
        controlArmed = false
        sendKey(.init(key, modifiers: modifiers))
    }

    func insertSymbol(_ text: String) { type(text) }

    func selectAll() { view?.evaluateJavaScript("window.shell.selectAll()") }

    private func insert(_ text: String) {
        view?.callAsyncJavaScript("window.shell.insert(text)", arguments: ["text": text],
                                  in: nil, in: .page, completionHandler: nil)
    }

    private func sendKey(_ key: OCTerminalHardwareKey) {
        view?.callAsyncJavaScript("window.shell.key(event)", arguments: ["event": key.event],
                                  in: nil, in: .page, completionHandler: nil)
    }
    #endif

    func apply(_ appearance: Appearance) {
        self.appearance = appearance
        let options: [String: Any] = [
            "size": appearance.size, "family": appearance.family, "dark": appearance.dark,
            "background": appearance.background, "foreground": appearance.foreground, "cursor": appearance.cursor
        ]
        view?.callAsyncJavaScript("window.shell.appearance(options)", arguments: ["options": options],
                                  in: nil, in: .page, completionHandler: nil)
    }

    func paste(_ text: String) {
        view?.callAsyncJavaScript("window.shell.paste(text)", arguments: ["text": text],
                                  in: nil, in: .page, completionHandler: nil)
    }

    enum CopiedPart: String { case selection, currentBuffer }

    func copy(_ part: CopiedPart) async -> Bool {
        guard let view,
              let text = try? await view.callAsyncJavaScript("return window.shell.copy(part)",
                                                              arguments: ["part": part.rawValue],
                                                              in: nil, contentWorld: .page) as? String,
              view === self.view, !text.isEmpty else { return false }
        return Self.setClipboard(text)
    }

    @discardableResult
    static func setClipboard(_ text: String) -> Bool {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        return true
        #endif
    }
}
