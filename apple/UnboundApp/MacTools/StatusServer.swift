import Foundation
import Security

/// Tells the app which permissions are missing, once on connecting and again after every change. Only the app this agent
/// belongs to may ask macOS for one.
@MainActor
final class StatusServer {
    private let listener: Int32
    private var accepting: (any DispatchSourceRead)?
    private var clients: [Int32: Client] = [:]
    private var timer: (any DispatchSourceTimer)?
    /// This running program's own build. After an update its children already are the new one.
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    private var checking = false
    private var last = ""

    private struct Client {
        let id = UUID()
        let source: any DispatchSourceRead
        let mayRequest: Bool
        var received = Data()
        var told = ""
    }

    init(listener: Int32) { self.listener = listener }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept() } }
        source.resume()
        accepting = source
    }

    private func accept() {
        let connection = Darwin.accept(listener, nil, nil)
        guard connection >= 0 else { return }
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        _ = fcntl(connection, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read(connection) } }
        source.setCancelHandler { close(connection) }
        clients[connection] = Client(source: source, mayRequest: Self.isOwnApp(connection))
        source.resume()
        if timer == nil {
            // Not a Timer: dispatchMain() runs no run loop, so that would never fire.
            let next = DispatchSource.makeTimerSource(queue: .main)
            next.schedule(deadline: .now() + 2, repeating: 2)
            next.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
            next.resume()
            timer = next
        }
        check()
    }

    private func read(_ connection: Int32) {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = Darwin.read(connection, &bytes, bytes.count)
        if count < 0, errno == EAGAIN { return }
        guard count > 0, var client = clients[connection], client.received.count < 4096 else { return drop(connection) }
        client.received.append(contentsOf: bytes.prefix(count))
        var lines: [Data] = []
        while let end = client.received.firstIndex(of: 10) {
            lines.append(Data(client.received[..<end]))
            client.received = Data(client.received[(end + 1)...])
        }
        clients[connection] = client
        for line in lines {
            struct Request: Decodable { let request: String }
            guard let name = (try? JSONDecoder().decode(Request.self, from: line))?.request,
                  let permission = Permission(rawValue: name) else { send(#"{"error":"unknown_request"}"#, to: connection); continue }
            guard client.mayRequest else { send(#"{"error":"not_allowed","request":"\#(permission.rawValue)"}"#, to: connection); continue }
            send(#"{"accepted":"\#(permission.rawValue)"}"#, to: connection)
            guard clients[connection]?.id == client.id else { return }
            let clientID = client.id
            let asked = permission.rawValue
            run(["request", asked]) { [weak self] _ in
                guard let self else { return }
                check()
                guard clients[connection]?.id == clientID else { return }
                // Check in a fresh child: macOS can keep telling a running program its old answer.
                run(["state", asked]) { [weak self] state in
                    guard let self, clients[connection]?.id == clientID else { return }
                    let result = Permission.State(rawValue: state)?.rawValue ?? Permission.State.unknown.rawValue
                    send(#"{"request":"\#(asked)","result":"\#(result)"}"#, to: connection)
                }
            }
        }
    }

    private func drop(_ connection: Int32) {
        clients.removeValue(forKey: connection)?.source.cancel()
        if clients.isEmpty { timer?.cancel(); timer = nil }
    }

    private func check() {
        guard !checking else { return }
        checking = true
        run(["check", build, Permission.executablePath(), String(getpid())]) { [weak self] report in
            guard let self else { return }
            checking = false
            if !report.isEmpty { last = report }
            for (connection, client) in clients where !last.isEmpty && client.told != last {
                clients[connection]?.told = last
                send(last, to: connection)
            }
        }
    }

    private func send(_ line: String, to connection: Int32) {
        let data = Data((line + "\n").utf8)
        let sent = data.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
        if sent != data.count { drop(connection) }
    }

    /// Runs this same program for one check or request.
    private func run(_ arguments: [String], then finish: @escaping @MainActor @Sendable (String) -> Void) {
        let process = Process()
        let output = Pipe()
        process.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "unbound-tools")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.terminationHandler = { _ in
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor in finish(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        do { try process.run() } catch { finish("") }
    }

    /// The other end must be the app around this agent, signed by the same team.
    private static func isOwnApp(_ connection: Int32) -> Bool {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(connection, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              let app = Bundle.main.bundleIdentifier, let team = ownTeam() else { return false }
        let attributes = [kSecGuestAttributeAudit: Data(bytes: &token, count: Int(size))] as CFDictionary
        let rule = "anchor apple generic and identifier \"\(app)\" and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func ownTeam() -> String? {
        var own: SecCode?
        var file: SecStaticCode?
        var details: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess
        else { return nil }
        return (details as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
