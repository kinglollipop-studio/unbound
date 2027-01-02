import CryptoKit
import SwiftUI
#if os(macOS)
import AppKit
import Network
import ServiceManagement
#endif

/// A macOS permission that tools on the owner's Mac need, as Unbound's background part reports it.
struct OCMacPermission: Decodable, Equatable, Identifiable, Sendable {
    enum State: String, Decodable, Sendable { case granted, missing, denied, unknown }

    let name: String
    let state: State
    var id: String { name }

    init(name: String, state: State) {
        self.name = name
        self.state = state
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        state = State(rawValue: try fields.decode(String.self, forKey: .state)) ?? .unknown
    }

    private enum CodingKeys: CodingKey { case name, state }

    /// The order the access page shows them in. Names that aren't here are left out.
    static let known = ["screen-recording", "accessibility", "messages-automation", "contacts", "full-disk-access"]

    /// macOS's own name for it, so the person finds the same words in System Settings.
    static func title(_ name: String) -> String? {
        switch name {
        case "screen-recording": "Screen Recording"
        case "accessibility": "Accessibility"
        case "messages-automation": "Messages"
        case "contacts": "Contacts"
        case "full-disk-access": "Full Disk Access"
        default: nil
        }
    }
}

/// A tool in the last turn stopped because Unbound lacks a permission on a Mac.
struct OCAccessNeed: Equatable, Identifiable, Sendable {
    let id: String
    let messageID: String
    let permission: String
    /// The Mac's name, when the tool gave it.
    let mac: String?

    /// The tool's error has a line such as `permission_missing: contacts on Mac Studio`.
    static func read(_ error: String) -> (permission: String, mac: String?)? {
        for line in error.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("permission_missing:") else { continue }
            let words = text.dropFirst("permission_missing:".count).trimmingCharacters(in: .whitespaces)
            let name = String(words.prefix { !$0.isWhitespace })
            guard OCMacPermission.known.contains(name) else { return nil }
            let rest = words.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
            let mac = rest.hasPrefix("on ") ? String(rest.dropFirst(3).prefix(60)) : ""
            return (name, mac.isEmpty ? nil : mac)
        }
        return nil
    }

    /// Only the newest turn counts: once the person writes again, the old need is over.
    static func latest(in rows: [OCMessage]) -> OCAccessNeed? {
        for row in rows.reversed() {
            if row.type == "user" { return nil }
            for tool in row.parts.compactMap(\.tool).reversed() where tool.error != .null {
                if let found = read(tool.error["message"].string ?? tool.error.rendered) {
                    return OCAccessNeed(id: tool.id, messageID: row.id, permission: found.permission, mac: found.mac)
                }
            }
        }
        return nil
    }

    var title: String { OCMacPermission.title(permission) ?? permission }

    var reply: String { "Unbound has \(title) access now. Try that again." }

    /// Two devices that continue the same turn send one message.
    func deliveryID(in session: String) -> String {
        let bytes = ["access-v1", session, messageID, permission].map { "\($0.utf8.count):\($0)" }.joined().utf8
        return "msg_" + SHA256.hash(data: Data(bytes)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Asks for a missing Mac permission in the chat that needs it, then lets the chat go on.
struct OCAccessCard: View {
    let need: OCAccessNeed
    let ready: () -> Void
    let dismiss: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(macOS)
    @State private var asked = false
    private let access = OCMacAccess.shared
    private var here: Bool { need.mac.map(OCMacAccess.isThisMac) ?? access.installed }
    private var granted: Bool { access.state(of: need.permission) == .granted }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "laptopcomputer").foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                Text(verbatim: heading).font(.headline).accessibilityAddTraits(.isHeader)
            }
            Text(verbatim: explanation).font(.subheadline).foregroundStyle(palette.muted)
            #if os(macOS)
            if here, let issue = access.issue {
                Text(verbatim: issue).font(.footnote).foregroundStyle(palette.warn)
            }
            #endif
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { notNow; main }
                VStack(spacing: 8) { main; notNow }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.ink)
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 22)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("access.card")
        #if os(macOS)
        .task(id: here) { if here { await access.watch() } }
        // The chat goes on by itself only after the person allowed it from this card.
        .onChange(of: granted) { _, granted in if granted, asked { ready() } }
        #endif
    }

    private var heading: String {
        switch need.permission {
        case "screen-recording": "Allow Unbound to see your screen"
        case "accessibility": "Allow Unbound to click and type"
        case "messages-automation": "Allow Unbound to use Messages"
        case "contacts": "Allow Unbound to find your contacts"
        default: "Allow Unbound to read your messages"
        }
    }

    private var explanation: String {
        let mac = need.mac ?? "your Mac"
        #if os(macOS)
        if here {
            if granted { return "\(need.title) is on. Unbound can try again." }
            if OCMacAccess.opensSettings(need.permission, state: access.state(of: need.permission)) {
                return "It needs \(need.title) on this Mac. Turn on Unbound in the page that opens. This continues by itself."
            }
            return "It needs \(need.title) on this Mac. macOS will ask you once. This continues by itself."
        }
        #endif
        return "It needs \(need.title) on \(mac). Open Unbound there to allow it, then try again."
    }

    private var notNow: some View { OCCardButton("Not now", .quiet, action: dismiss) }

    @ViewBuilder private var main: some View {
        #if os(macOS)
        if here, !granted {
            OCCardButton(OCMacAccess.opensSettings(need.permission, state: access.state(of: need.permission)) ? "Open System Settings" : "Allow",
                         .main, busy: access.busy) {
                asked = true
                Task { await access.allow(need.permission) }
            }
            .disabled(access.busy)
            .accessibilityIdentifier("access.allow")
        } else { retry }
        #else
        retry
        #endif
    }

    private var retry: some View {
        OCCardButton("Try again", .main, action: ready).accessibilityIdentifier("access.retry")
    }
}

#if os(macOS)
/// How macOS starts and stops Unbound's background part. Tests use a stand-in, so they never touch the real one.
@MainActor
protocol OCMacAgent {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
}

private struct OCMacService: OCMacAgent {
    private let service = OCBuildProfile.current.macToolsAgentPlist.map { SMAppService.agent(plistName: $0) }
    var status: SMAppService.Status { service?.status ?? .notRegistered }
    func register() throws {
        guard let service else { throw OCError("Mac tools aren’t configured for this build.") }
        try service.register()
    }
    func unregister() async throws {
        guard let service else { return }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            service.unregister { @Sendable error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }
}

/// Waits for the background part to answer a request. Only one wait runs at a time, and each ends exactly once.
@MainActor
final class OCAnswerWait {
    private let sleep: @MainActor (Duration) async -> Void
    private var current: (id: UUID, name: String, finish: (Bool) -> Void)?

    init(sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// False when no answer came in time. Once accepted, a macOS prompt may stay open longer. A newer wait ends this one.
    func wait(for name: String, atMost limit: Duration = .seconds(5)) async -> Bool {
        end(answered: true)
        return await withCheckedContinuation { continuation in
            let id = UUID()
            let timer = Task { [weak self, sleep] in
                await sleep(limit)
                guard !Task.isCancelled, self?.current?.id == id else { return }
                self?.end(answered: false)
            }
            current = (id, name, { answered in
                timer.cancel()
                continuation.resume(returning: answered)
            })
        }
    }

    func arrived(for name: String) {
        if current?.name == name { end(answered: true) }
    }

    private func end(answered: Bool) {
        let ended = current
        current = nil
        ended?.finish(answered)
    }
}

/// How an update leaves the background part. Installer checks require real evidence of a replacement.
public enum OCMacHelperUpdate: String, Sendable, Equatable {
    case current, restarted, off, failed
}

/// The app's side of Unbound's background part on this Mac. It registers the part, shows what macOS allows, and asks
/// macOS for more when the person presses a button.
@MainActor @Observable
public final class OCMacAccess {
    public static let shared = OCMacAccess()

    private(set) var permissions: [OCMacPermission] = []
    private(set) var issue: String?
    private(set) var busy = false
    private(set) var status = SMAppService.Status.notRegistered
    private var build: String?
    private var helperPath: String?
    @ObservationIgnored private let probe: @MainActor () async -> Report?
    @ObservationIgnored private let pause: @MainActor (Duration) async -> Void
    @ObservationIgnored private var link: NWConnection?
    @ObservationIgnored private var received = Data()
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var asked: [String: OCMacPermission.State] = [:]
    @ObservationIgnored private let answers = OCAnswerWait()

    @ObservationIgnored private let agent: any OCMacAgent
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let folder: URL?
    @ObservationIgnored private let isInstalledApp: Bool
    private static let offKey = "unbound.macTools.off"

    private convenience init() {
        let folder = OCBuildProfile.current.macToolsStoragePath.map { URL.applicationSupportDirectory.appending(path: $0) }
        self.init(agent: OCMacService(), defaults: .standard, folder: folder, isInstalledApp: Self.isInstalledApp,
                  pause: { try? await Task.sleep(for: $0) })
    }

    init(agent: any OCMacAgent, defaults: UserDefaults, folder: URL?, isInstalledApp: Bool,
         probe: (@MainActor () async -> Report?)? = nil,
         pause: (@MainActor (Duration) async -> Void)? = nil) {
        self.agent = agent
        self.defaults = defaults
        self.folder = folder
        self.isInstalledApp = isInstalledApp
        self.probe = probe ?? {
            guard let folder else { return nil }
            return await Self.readStatusReportOffMain(folder: folder)
        }
        self.pause = pause ?? { try? await Task.sleep(for: $0) }
        status = agent.status
    }

    static var ownBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var ownHelperPath: String {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return executable.deletingLastPathComponent().appending(path: "unbound-tools")
            .resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func matches(_ report: Report, build: String, path: String) -> Bool {
        guard let reportPath = report.path else { return false }
        return report.build == build && normalized(reportPath) == normalized(path)
    }

    private var helperMatchesApp: Bool {
        let currentBuild = Self.ownBuild, expectedPath = Self.ownHelperPath
        guard !currentBuild.isEmpty, !expectedPath.isEmpty, build == currentBuild, let helperPath else { return false }
        return Self.normalized(helperPath) == Self.normalized(expectedPath)
    }

    private func apply(_ report: Report) {
        build = report.build
        helperPath = report.path
        let shown = OCMacPermission.known.compactMap { name in report.permissions.first { $0.name == name } }
        if permissions != shown { permissions = shown }
    }

    /// The person turned the background part off, so only they turn it on again.
    private var turnedOff: Bool { defaults.bool(forKey: Self.offKey) }

    /// Tools are set up on this Mac, or its background part already runs.
    var installed: Bool { status == .enabled || status == .requiresApproval || hasTools }

    private var hasTools: Bool {
        guard let folder else { return false }
        let files = try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Programs").path(percentEncoded: false))
        return files?.contains { !$0.hasPrefix(".") } == true
    }

    /// A test copy must not take over the installed app's background part.
    private static var isInstalledApp: Bool {
        let place = Bundle.main.bundleURL.deletingLastPathComponent().resolvingSymlinksInPath()
        return [URL.applicationDirectory, URL.homeDirectory.appending(path: "Applications")]
            .contains { $0.resolvingSymlinksInPath().path == place.path }
    }

    nonisolated static func isThisMac(_ name: String) -> Bool {
        func plain(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let names = [Host.current().localizedName, ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init)]
        return names.compactMap { $0 }.map(plain).contains(plain(name))
    }

    func state(of name: String) -> OCMacPermission.State {
        permissions.first { $0.name == name }?.state ?? .unknown
    }

    private nonisolated static func isPrompted(_ name: String) -> Bool {
        ["messages-automation", "contacts"].contains(name)
    }

    /// macOS asks for these only once, or never.
    static func opensSettings(_ name: String, state: OCMacPermission.State) -> Bool {
        state == .denied || !isPrompted(name)
    }

    /// Starts the background part where tools are set up, and replaces an older one after an update.
    public func start() async {
        status = agent.status
        guard isInstalledApp, !turnedOff, !Task.isCancelled else { return }
        if status == .enabled {
            for _ in 0..<20 where build == nil {
                if Task.isCancelled { return }
                if let report = await probe() { apply(report); break }
                await pause(.milliseconds(500))
            }
            guard !Task.isCancelled, !helperMatchesApp else { return }
            await restart()
        } else if status != .requiresApproval, hasTools {
            register()
        }
    }

    /// Uses the app's own lifecycle to replace a helper left by an older bundle, without disturbing the rest of the app.
    /// The installer calls this through the installed app and then proves the helper path and screen pixels itself.
    public func updateHelperForInstaller() async -> OCMacHelperUpdate {
        guard folder != nil, isInstalledApp, !Task.isCancelled, !Self.ownBuild.isEmpty, !Self.ownHelperPath.isEmpty else {
            return .failed
        }
        if turnedOff {
            close()
            try? await agent.unregister()
            await waitForOldHelperToStop()
            status = agent.status
            build = nil
            helperPath = nil
            return .off
        }
        return await replaceHelper() ? .restarted : .failed
    }

    func turnOn() {
        issue = nil
        guard folder != nil else {
            issue = "Mac tools aren’t configured for this build."
            return
        }
        guard isInstalledApp else {
            issue = "Move Unbound to the Applications folder first."
            return
        }
        defaults.removeObject(forKey: Self.offKey)
        register()
    }

    /// Stops the background part and keeps it off, also after a relaunch or an update, until `turnOn()`.
    func turnOff() async {
        guard folder != nil, isInstalledApp, !busy else { return }
        busy = true
        issue = nil
        defer { busy = false }
        // Saved first, so a restart that is under way doesn't start it again.
        defaults.set(true, forKey: Self.offKey)
        try? await agent.unregister()
        status = agent.status
        if status == .enabled {
            defaults.removeObject(forKey: Self.offKey)
            issue = "macOS couldn’t stop Unbound’s background part. Try again."
            return
        }
        close()
        permissions = []
        build = nil
        helperPath = nil
    }

    private func register() {
        do { try agent.register() } catch {
            if agent.status != .requiresApproval { issue = "macOS couldn’t start Unbound’s background part. Try again." }
        }
        status = agent.status
        if status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @discardableResult
    func restart() async -> Bool {
        await replaceHelper()
    }

    private func replaceHelper() async -> Bool {
        let currentBuild = Self.ownBuild, expectedPath = Self.ownHelperPath
        guard folder != nil, !Task.isCancelled, !turnedOff, !currentBuild.isEmpty, !expectedPath.isEmpty else {
            status = agent.status
            return false
        }
        close()
        build = nil
        helperPath = nil
        try? await agent.unregister()
        await waitForOldHelperToStop()
        if Task.isCancelled || turnedOff {
            status = agent.status
            return false
        }
        var registered = false
        for _ in 0..<12 {
            if Task.isCancelled || turnedOff { break }
            do { try agent.register(); registered = true; break }
            catch { await pause(.seconds(1)) }
        }
        status = agent.status
        guard registered else { return false }
        for _ in 0..<20 {
            if Task.isCancelled || turnedOff { break }
            if let report = await probe(), Self.matches(report, build: currentBuild, path: expectedPath) {
                apply(report)
                status = agent.status
                return true
            }
            await pause(.milliseconds(500))
        }
        close()
        build = nil
        helperPath = nil
        status = agent.status
        return false
    }

    /// The old helper may need its five second grace period to stop its screen child before launchd starts the new one.
    private func waitForOldHelperToStop() async {
        for attempt in 0..<14 {
            if Task.isCancelled || turnedOff { return }
            if await probe() == nil { return }
            if attempt < 13 { await pause(.milliseconds(500)) }
        }
    }

    /// Keeps `permissions` current until the calling view goes away.
    func watch() async {
        watchers += 1
        defer {
            watchers -= 1
            if watchers == 0 { close() }
        }
        while !Task.isCancelled {
            status = agent.status
            if status == .enabled { connect() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func allow(_ name: String) async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { busy = false }
        if status != .enabled {
            turnOn()
            guard status == .enabled else { return }
        }
        connect()
        for _ in 0..<10 where permissions.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
        let state = state(of: name)
        guard state != .granted else { return }
        if name == "messages-automation", state != .denied { await openMessages() }
        // Asking also adds Unbound to the list in System Settings, so the person only has to turn it on.
        if state != .denied {
            asked[name] = state
            request(name)
        }
        if Self.opensSettings(name, state: state) {
            if let page = Self.settings(name) { NSWorkspace.shared.open(page) }
        } else if await !answers.wait(for: name) {
            issue = "Unbound’s background part didn’t answer. Try again."
        }
    }

    /// macOS can only ask about an app that is open.
    private func openMessages() async {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").isEmpty,
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") else { return }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: options)
        try? await Task.sleep(for: .seconds(1))
    }

    static func settings(_ name: String) -> URL? {
        let page = switch name {
        case "screen-recording": "ScreenCapture"
        case "accessibility": "Accessibility"
        case "messages-automation": "Automation"
        case "contacts": "Contacts"
        case "microphone": "Microphone"
        default: "AllFiles"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + page)
    }

    // MARK: Status socket

    private func connect() {
        guard link == nil, let folder else { return }
        let path = folder.appending(path: "status.sock").path(percentEncoded: false)
        // Network stops the app on a longer path. The service can't listen on one either.
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return }
        let next = NWConnection(to: .unix(path: path), using: .tcp)
        link = next
        received = Data()
        next.stateUpdateHandler = { [weak self, weak next] state in
            MainActor.assumeIsolated {
                guard let self, let next else { return }
                switch state {
                case .failed, .waiting: self.drop(next)
                default: break
                }
            }
        }
        next.start(queue: .main)
        read(next)
    }

    private func read(_ from: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, self.link === from else { return }
                if let data { self.take(data) }
                if done || error != nil || self.received.count > 65_536 { self.drop(from) } else { self.read(from) }
            }
        }
    }

    private func take(_ data: Data) {
        received.append(data)
        while let end = received.firstIndex(of: 10) {
            let line = Data(received[..<end])
            received = Data(received[(end + 1)...])
            if let report = Self.report(line) {
                apply(report)
            } else if let answer = Self.answer(line) {
                handle(answer)
            }
        }
    }

    private func handle(_ answer: Answer) {
        guard let before = asked[answer.name] else { return }
        answers.arrived(for: answer.name)
        if case .ended(_, .granted) = answer { issue = nil }
        if let text = Self.issue(for: answer) { issue = text }
        if Self.opensPage(after: answer, from: before), let page = Self.settings(answer.name) { NSWorkspace.shared.open(page) }
    }

    struct Report: Decodable, Sendable {
        let version: Int
        let build: String
        let permissions: [OCMacPermission]
        let path: String?
        let pid: Int?
    }

    nonisolated static func report(_ line: Data) -> Report? {
        guard let report = try? JSONDecoder().decode(Report.self, from: line), report.version == 1 else { return nil }
        return report
    }

    /// Reads one status report without changing the watch connection and without blocking the main actor. Each attempt
    /// is short so a vanished helper fails fast, but a connected silent socket must not freeze the app.
    nonisolated static func readStatusReportOffMain(folder: URL?) async -> Report? {
        guard let folder else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Report?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: readStatusReport(folder: folder))
            }
        }
    }

    /// Reads one status report without changing the watch connection. Each attempt is short so a vanished helper fails fast.
    nonisolated static func readStatusReport(folder: URL) -> Report? {
        let path = folder.appending(path: "status.sock").path(percentEncoded: false)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4096)
        var line = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while line.count < 65_536, ProcessInfo.processInfo.systemUptime < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = max(1, Int32(min(1, deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            let ready = poll(&descriptor, 1, remaining)
            if ready < 0 { if errno == EINTR { continue }; return nil }
            if ready == 0 { return nil }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 {
                line.append(contentsOf: bytes.prefix(count))
                if let end = line.firstIndex(of: 10) { return report(Data(line[..<end])) }
            } else if count == 0 {
                return nil
            } else if errno != EINTR && errno != EAGAIN {
                return nil
            }
        }
        return nil
    }

    enum Answer: Equatable, Sendable {
        case accepted(String)
        case refused(String)
        case ended(String, OCMacPermission.State)

        var name: String {
            switch self {
            case .accepted(let name), .refused(let name), .ended(let name, _): name
            }
        }
    }

    nonisolated static func answer(_ line: Data) -> Answer? {
        struct Line: Decodable {
            let accepted: String?
            let error: String?
            let request: String?
            let result: String?
        }
        guard let decoded = try? JSONDecoder().decode(Line.self, from: line) else { return nil }
        if let name = decoded.accepted, OCMacPermission.known.contains(name) {
            return .accepted(name)
        }
        if decoded.error == "not_allowed", let name = decoded.request, OCMacPermission.known.contains(name) {
            return .refused(name)
        }
        if decoded.error == nil, let name = decoded.request, let result = decoded.result,
           !result.isEmpty, OCMacPermission.known.contains(name) {
            return .ended(name, OCMacPermission.State(rawValue: result) ?? .unknown)
        }
        return nil
    }

    /// Only Contacts and Messages need a sentence after an attempt; the others already open System Settings.
    nonisolated static func issue(for answer: Answer) -> String? {
        switch answer {
        case .accepted, .ended(_, .granted):
            return nil
        case .refused:
            return "Unbound’s background part refused the request. Reopen Unbound, then try again."
        case .ended(let name, let state):
            guard isPrompted(name), let title = OCMacPermission.title(name) else { return nil }
            return switch state {
            case .denied: "\(title) is turned off for Unbound. Turn it on in System Settings."
            case .missing, .unknown: "macOS didn’t ask about \(title). Check System Settings, then try again."
            case .granted: nil
            }
        }
    }

    /// Only where macOS didn’t ask. Someone who just said no to its prompt doesn’t need System Settings in front of them.
    nonisolated static func opensPage(after answer: Answer, from before: OCMacPermission.State) -> Bool {
        guard case .ended(let name, let state) = answer, isPrompted(name), state != .granted else { return false }
        return state != .denied || before != .missing
    }

    private func request(_ name: String) {
        guard let line = try? JSONEncoder().encode(["request": name]) else { return }
        link?.send(content: line + Data([10]), completion: .contentProcessed { _ in })
    }

    private func drop(_ old: NWConnection) {
        guard link === old else { return }
        close()
    }

    private func close() {
        link?.cancel()
        link = nil
        received = Data()
    }
}
#endif
