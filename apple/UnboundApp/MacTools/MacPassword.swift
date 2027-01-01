import AppKit
import ApplicationServices
import CryptoKit
import Security

/// Puts the owner's password into the one macOS password window that is open, for one connection from Unbound's server.
/// It says what the window shows and gives a key made for it, waits for the sealed password, and fills in that window or
/// nothing. The password is never written anywhere, and this process ends with the connection.
@MainActor
final class MacPassword {
    /// Apple's program for passkeys, in Safari and other browsers. Being signed by Apple isn't enough: osascript is too, and
    /// shows any text.
    private static let passkeyOwner = "com.apple.AuthenticationServices.Helper"
    /// Draws the box inside the passkey window.
    private static let boxOwner = "com.apple.LocalAuthenticationRemoteService"
    private static let accountOwner = "com.apple.AuthKitUI.AKAppSSOExtension"
    private static let accountBoxOwner = "com.apple.AuthKitUI.AKAuthorizationRemoteViewService"

    private enum Prompt: Equatable {
        case passkey
        case appleAccount(authentication: pid_t)
    }

    private struct Reply: Encodable {
        var state: String
        var app, text, key: String?
    }

    private struct Window {
        let element, box: AXUIElement
        let pid, screenOwner: pid_t
        let started: UInt64
        let prompt: Prompt
        let app, text: String
        let frame: CGRect

        /// The same window, still showing the same thing at the same place.
        func isSame(as other: Window) -> Bool {
            CFEqual(element, other.element) && CFEqual(box, other.box) && pid == other.pid && started == other.started
                && screenOwner == other.screenOwner && prompt == other.prompt && app == other.app && text == other.text && frame == other.frame
        }
    }

    private var window: Window?
    /// Used once. A sealed password can't be sent again.
    private var key: Curve25519.KeyAgreement.PrivateKey?
    private var missing = 0
    private var received = Data()
    private var sources: [any DispatchSourceProtocol] = []

    func run() {
        _ = signal(SIGPIPE, SIG_IGN)
        // The password must not end up in a file if this stops halfway.
        var none = rlimit(rlim_cur: 0, rlim_max: 0)
        setrlimit(RLIMIT_CORE, &none)
        guard AXIsProcessTrusted() else { return end("permission") }
        guard !Self.isLocked else { return end("locked") }
        var found = Self.windows()
        // One that is still sliding into place would count as changed.
        for _ in 0..<5 {
            usleep(300_000)
            if !found.isEmpty, found.allSatisfy(Self.isStill) { break }
            found = Self.windows()
        }
        guard found.count == 1 else { return end(found.isEmpty ? "none" : "several") }
        offer(found[0])
        let reading = DispatchSource.makeReadSource(fileDescriptor: 0, queue: .main)
        reading.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read() } }
        reading.resume()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.watch() } }
        timer.resume()
        sources = [reading, timer]
    }

    private func offer(_ window: Window) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        self.window = window
        self.key = key
        send(Reply(state: "open", app: window.app, text: window.text, key: key.publicKey.rawRepresentation.base64EncodedString()))
    }

    private func watch() {
        guard let window else { return }
        // One failed reading doesn't mean that it's gone.
        missing = Self.isStill(window) ? 0 : missing + 1
        if missing == 3 { end("closed") }
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(0, &bytes, bytes.count)
        guard count > 0 else { exit(0) }
        received.append(contentsOf: bytes.prefix(count))
        guard received.count < 8192 else { exit(64) }
        guard let last = received.firstIndex(of: 10) else { return }
        let line = String(decoding: received[..<last], as: UTF8.self)
        received = Data(received[(last + 1)...])
        fill(line)
    }

    private func fill(_ sealed: String) {
        guard let window, let key else { return }
        self.key = nil
        guard Self.isStill(window) else { return end("closed") }
        guard let value = try? OCMacPasswordSeal.open(sealed, key: key, app: window.app, text: window.text) else { return end("damaged") }
        // A box without the focus shows a new value but doesn't pass it on.
        guard Self.set(window.box, kAXFocusedAttribute, kCFBooleanTrue), Self.wait({ Self.value(window.box, kAXFocusedAttribute) as? Bool == true }),
              Self.isStill(window), Self.set(window.box, kAXValueAttribute, value as CFString) else { return end("closed") }
        guard Self.wait({ Self.text(window.box, kAXValueAttribute).count == value.count }), Self.isStill(window) else {
            _ = Self.set(window.box, kAXValueAttribute, "" as CFString)
            return end("failed")
        }
        // A window that closes at once can cut the answer off, so only the window tells how it went.
        _ = AXUIElementPerformAction(window.box, kAXConfirmAction as CFString)
        // A wrong password leaves the window open, perhaps with other words in it. A closed one was probably right, but
        // someone may have closed it.
        missing = 0
        let closed = Self.wait(atMost: 4) {
            missing = Self.isThere(window) ? 0 : missing + 1
            return missing == 5
        }
        missing = 0
        _ = Self.set(window.box, kAXValueAttribute, "" as CFString)
        guard !closed, let again = Self.windows().first(where: { CFEqual($0.element, window.element) }), again.app == window.app else {
            return end("entered")
        }
        self.window = again
        send(Reply(state: "refused"))
        offer(again)
    }

    // MARK: The window

    private static func windows() -> [Window] {
        let running = programs()
        let passkeys = running[passkeyOwner, default: []].flatMap { pid -> [Window] in
            guard isApple(pid, passkeyOwner) else { return [] }
            let app = application(pid)
            return ((value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
                + [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { other(app, $0) }).compactMap { passkey($0, of: pid) }
        }
        let accounts = running["AKAppSSOExtension_macOS", default: []].flatMap { pid -> [Window] in
            guard isApple(pid, accountOwner),
                  let sheet = other(application(pid), kAXFocusedWindowAttribute) else { return [] }
            return running["LocalAuthenticationRemoteService", default: []].compactMap {
                appleAccount(sheet, of: pid, authentication: $0)
            }
        }
        return (passkeys + accounts).reduce(into: []) { found, window in
            if !found.contains(where: { CFEqual($0.box, window.box) }) { found.append(window) }
        }
    }

    /// Nil unless it has one password box, names a website, and has a place on the screen.
    private static func passkey(_ element: AXUIElement, of pid: pid_t) -> Window? {
        var boxes: [AXUIElement] = [], words = site(of: element)
        walk(element) { part in
            if text(part, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { boxes.append(part) }
            if text(part, kAXRoleAttribute) == kAXStaticTextRole {
                let word = text(part, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !word.isEmpty, !words.contains(word) { words.append(word) }
            }
        }
        // macOS puts this invisible mark in front of the website's name, so that nothing in it can reorder the sentence.
        guard boxes.count == 1, words.contains(where: { $0.contains("\u{2066}") }),
              let frame = frame(element), let started = started(pid), isOnScreen(frame, of: pid) else { return nil }
        guard let owner = owner(of: boxes[0]), owner == pid || isApple(owner, boxOwner) else { return nil }
        return Window(element: element, box: boxes[0], pid: pid, screenOwner: pid, started: started, prompt: .passkey, app: asker(pid),
                      text: short(words.joined(separator: "\n"), 600), frame: frame)
    }

    /// AuthKit presents a sheet in the requesting app. Its secure box must also be the one presented by LocalAuthentication
    /// for this AuthKit instance. An Apple Account password form (or an administrator request) isn't that local password box.
    private static func appleAccount(_ sheet: AXUIElement, of pid: pid_t, authentication: pid_t) -> Window? {
        guard isApple(pid, accountOwner), text(sheet, kAXRoleAttribute) == kAXSheetRole,
              let presenter = owner(of: sheet), let app = appName(presenter),
              let frame = frame(sheet), let started = started(pid), isOnScreen(frame, of: presenter) else { return nil }
        var boxes: [AXUIElement] = [], words: [String] = []
        walk(sheet) { part in
            if text(part, kAXRoleAttribute) == kAXTextFieldRole, text(part, kAXSubroleAttribute) == kAXSecureTextFieldSubrole {
                boxes.append(part)
            }
            if text(part, kAXRoleAttribute) == kAXStaticTextRole, owner(of: part) == pid {
                let word = text(part, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !word.isEmpty, !words.contains(word) { words.append(word) }
            }
        }
        guard boxes.count == 1, !words.isEmpty, let box = boxes.first,
              localPasswordBox(box, of: pid, authentication: authentication) else { return nil }
        return Window(element: sheet, box: box, pid: pid, screenOwner: presenter, started: started,
                      prompt: .appleAccount(authentication: authentication), app: app,
                      text: short(words.joined(separator: "\n"), 600), frame: frame)
    }

    private static func localPasswordBox(_ box: AXUIElement, of pid: pid_t, authentication: pid_t) -> Bool {
        #if UNBOUND_PASSWORD_TEST
        if pid == authentication, owner(of: box) == pid, isFixture(pid) { return true }
        #endif
        guard let renderer = owner(of: box), isApple(renderer, accountBoxOwner), host(renderer) == pid,
              isApple(authentication, boxOwner), host(authentication) == pid,
              let window = other(application(authentication), kAXFocusedWindowAttribute) else { return false }
        var matches = false
        walk(window) { if CFEqual($0, box) { matches = true } }
        return matches
    }

    /// Counted as the server counts it, where an emoji is more than one. It would refuse a longer text.
    private static func short(_ text: String, _ most: Int) -> String {
        var text = String(text.prefix(most))
        while text.utf16.count > most { text.removeLast() }
        return text
    }

    /// The box is in a sheet of its own. The one behind it names the website.
    private static func site(of element: AXUIElement) -> [String] {
        guard let behind = other(element, kAXParentAttribute), text(behind, kAXIdentifierAttribute) == "AuthorizationView" else { return [] }
        for group in value(behind, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            let parts = value(group, kAXChildrenAttribute) as? [AXUIElement] ?? []
            guard parts.contains(where: { text($0, kAXRoleAttribute) == "AXHeading" }) else { continue }
            return parts.filter { text($0, kAXRoleAttribute) == kAXStaticTextRole }.map { text($0, kAXValueAttribute) }.filter { !$0.isEmpty }
        }
        return []
    }

    private static func isStill(_ window: Window) -> Bool {
        guard !isLocked else { return false }
        switch window.prompt {
        case .passkey:
            return isApple(window.pid, passkeyOwner) && passkey(window.element, of: window.pid)?.isSame(as: window) == true
        case .appleAccount(let authentication):
            return appleAccount(window.element, of: window.pid, authentication: authentication)?.isSame(as: window) == true
        }
    }

    private static func isThere(_ window: Window) -> Bool {
        started(window.pid) == window.started && frame(window.element).map { isOnScreen($0, of: window.screenOwner) } == true
    }

    private static func walk(_ element: AXUIElement, depth: Int = 0, _ visit: (AXUIElement) -> Void) {
        guard depth < 30 else { return }
        visit(element)
        for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth: depth + 1, visit) }
    }

    private static func isOnScreen(_ frame: CGRect, of pid: pid_t) -> Bool {
        let owners = [pid, host(pid)]
        let shown = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return shown.contains { item in
            guard let owner = item[kCGWindowOwnerPID as String] as? pid_t, owners.contains(owner), let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let place = CGRect(dictionaryRepresentation: bounds) else { return false }
            return abs(place.midX - frame.midX) < 2 && abs(place.midY - frame.midY) < 2
        }
    }

    private static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    // MARK: Who is asking

    /// The browser whose window a passkey sheet is in.
    private static func host(_ pid: pid_t) -> pid_t? {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        let host = unsafeBitCast(symbol, to: Responsible.self)(pid)
        return host > 0 && host != pid ? host : nil
    }

    /// The app that a passkey window belongs to.
    private static func asker(_ pid: pid_t) -> String {
        host(pid).flatMap(appName) ?? "macOS"
    }

    private static func appName(_ pid: pid_t) -> String? {
        guard let app = NSRunningApplication(processIdentifier: pid), let name = app.localizedName else { return nil }
        // Any app can call itself Safari.
        return short(satisfies(pid, "anchor apple") ? name : "\(app.bundleIdentifier ?? "unknown") (\(name))", 80)
    }

    private static func isApple(_ pid: pid_t, _ identifier: String) -> Bool {
        #if UNBOUND_PASSWORD_TEST
        if isFixture(pid) { return true }
        #endif
        return satisfies(pid, "anchor apple and identifier \"\(identifier)\"")
    }

    #if UNBOUND_PASSWORD_TEST
    private static func isFixture(_ pid: pid_t) -> Bool {
        satisfies(pid, "identifier \"org.example.unbound.macpwtest\"")
    }
    #endif

    private static func satisfies(_ pid: pid_t, _ rule: String) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Candidate processes, by executable name. Their signature decides, not the name.
    private static func programs() -> [String: [pid_t]] {
        var all = [pid_t](repeating: 0, count: 16_384)
        let count = Int(proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size)))
        return all.prefix(max(0, count)).reduce(into: [:]) { found, pid in
            var path = [UInt8](repeating: 0, count: 4096)
            let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
            let name = String(String(decoding: path.prefix(max(0, length)), as: UTF8.self).split(separator: "/").last ?? "")
            #if UNBOUND_PASSWORD_TEST
            if name == "unbound-password-test" {
                for key in [passkeyOwner, "AKAppSSOExtension_macOS", "LocalAuthenticationRemoteService"] { found[key, default: []].append(pid) }
            }
            #endif
            if [passkeyOwner, "AKAppSSOExtension_macOS", "LocalAuthenticationRemoteService"].contains(name) {
                found[name, default: []].append(pid)
            }
        }
    }

    /// A process ID can be given out again. Its start can't.
    private static func started(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    // MARK: Accessibility

    private static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        return app
    }

    private static func owner(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func other(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let other = value(element, name), CFGetTypeID(other) == AXUIElementGetTypeID() else { return nil }
        return (other as! AXUIElement)
    }

    private static func text(_ element: AXUIElement, _ name: String) -> String { value(element, name) as? String ?? "" }

    private static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let origin = value(element, kAXPositionAttribute), let extent = value(element, kAXSizeAttribute),
              CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(origin as! AXValue, .cgPoint, &frame.origin), AXValueGetValue(extent as! AXValue, .cgSize, &frame.size) else { return nil }
        return frame
    }

    private static func wait(atMost seconds: Double = 1, _ done: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !done() {
            if ProcessInfo.processInfo.systemUptime > end { return false }
            usleep(50_000)
        }
        return true
    }

    // MARK: The connection

    private func send(_ reply: Reply) {
        guard let line = try? JSONEncoder().encode(reply) else { return }
        let data = line + Data([10])
        if data.withUnsafeBytes({ write(1, $0.baseAddress, $0.count) }) != data.count { exit(0) }
    }

    private func end(_ state: String) {
        send(Reply(state: state))
        exit(0)
    }
}
