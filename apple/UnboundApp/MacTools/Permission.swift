import ApplicationServices
import Contacts
import CoreGraphics
import Darwin
import Foundation

/// A macOS permission that Unbound's tools need, under the stable name the app shows.
enum Permission: String, CaseIterable {
    case fullDiskAccess = "full-disk-access"
    case messagesAutomation = "messages-automation"
    case contacts
    case accessibility
    case screenRecording = "screen-recording"

    enum State: String { case granted, missing, denied, unknown }

    /// The OpenCode servers that need it.
    var tools: [String] {
        switch self {
        case .fullDiskAccess, .contacts: ["imessage", "imessage-send"]
        case .messagesAutomation: ["imessage-send"]
        case .accessibility, .screenRecording: ["mac-studio", "noca"]
        }
    }

    /// Never shows a prompt. macOS answers for Messages only while it is open, so its last answer is kept in `folder`.
    func state(folder: URL) -> State {
        guard self == .messagesAutomation else { return answer }
        return Self.lastKnown(answer, in: folder.appending(path: "messages-automation"))
    }

    /// A real answer replaces the kept one. Without a real one, the kept one counts.
    static func lastKnown(_ answer: State, in file: URL) -> State {
        let kept = (try? String(contentsOf: file, encoding: .utf8)).flatMap(State.init) ?? .unknown
        guard answer != .unknown else { return kept }
        if answer != kept { try? Data(answer.rawValue.utf8).write(to: file, options: .atomic) }
        return answer
    }

    private var answer: State {
        switch self {
        case .fullDiskAccess:
            let descriptor = open(URL.libraryDirectory.appending(path: "Messages/chat.db").path(percentEncoded: false), O_RDONLY)
            if descriptor >= 0 { close(descriptor); return .granted }
            return errno == EPERM || errno == EACCES ? .missing : .unknown
        case .messagesAutomation:
            return switch Self.messages(asking: false) {
            case noErr: .granted
            case OSStatus(errAEEventNotPermitted): .denied
            case OSStatus(errAEEventWouldRequireUserConsent): .missing
            default: .unknown // Messages isn't open, for example
            }
        case .contacts:
            return switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: .granted
            case .notDetermined: .missing
            case .denied, .restricted, .limited: .denied
            @unknown default: .unknown
            }
        case .accessibility: return AXIsProcessTrusted() ? .granted : .missing
        case .screenRecording: return CGPreflightScreenCaptureAccess() ? .granted : .missing
        }
    }

    /// Lets macOS ask the owner. Nothing can ask for Full Disk Access.
    func request() {
        switch self {
        case .fullDiskAccess: break
        case .messagesAutomation: _ = Self.messages(asking: true)
        case .contacts:
            let answered = DispatchSemaphore(value: 0)
            CNContactStore().requestAccess(for: .contacts) { _, _ in answered.signal() }
            answered.wait()
        case .accessibility: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        }
    }

    private static func messages(asking: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.MobileSMS")
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, asking)
    }

    private static func pathString(_ pointer: UnsafePointer<CChar>) -> String {
        String(decoding: UnsafeRawBufferPointer(start: pointer, count: strlen(pointer)), as: UTF8.self)
    }

    /// The running program's canonical path, so a helper left in a moved app can be told apart from the installed one.
    static func executablePath() -> String {
        var size = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return "" }
        guard let resolved = realpath(buffer, nil) else { return pathString(buffer) }
        defer { free(resolved) }
        return pathString(resolved)
    }

    /// One line of JSON with a fixed order, so an unchanged report is the same text. `build` and `path` are the
    /// background part's own: an old one that names another build or bundle gets replaced by the app.
    static func report(build: String, folder: URL, path: String = "", pid: Int32 = getpid()) -> String {
        struct Item: Encodable { let name, state: String; let tools: [String] }
        struct Report: Encodable { let version = 1; let build: String; let path: String; let pid: Int32; let permissions: [Item] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let items = allCases.map { Item(name: $0.rawValue, state: $0.state(folder: folder).rawValue, tools: $0.tools) }
        return (try? encoder.encode(Report(build: build, path: path, pid: pid, permissions: items))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
