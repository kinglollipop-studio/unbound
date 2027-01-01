import Foundation

struct OCPty {
    static let loginMarkerPrefix = "unbound-claude-login-"

    struct SSHDestination: Equatable, Sendable {
        let host: String
        let user: String?

        init?(host: String, user: String = "") {
            let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let user = user.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.valid(host, length: 253, allowsDot: true),
                  user.isEmpty || Self.valid(user, length: 64, allowsDot: false) else { return nil }
            self.host = host
            self.user = user.isEmpty ? nil : user
        }

        /// Reads back the arguments `createBody` sends, so a running SSH shell keeps its name.
        init?(arguments: [String]) {
            guard let end = arguments.firstIndex(of: "--"), end + 2 == arguments.count else { return nil }
            let options = Array(arguments[..<end])
            guard options.isEmpty || (options.count == 2 && options[0] == "-l") else { return nil }
            self.init(host: arguments[end + 1], user: options.last ?? "")
        }

        var name: String { user.map { "\($0)@\(host)" } ?? host }

        private static func valid(_ value: String, length: Int, allowsDot: Bool) -> Bool {
            let bytes = value.utf8
            guard let first = bytes.first, isNameCharacter(first), bytes.count <= length else { return false }
            return bytes.allSatisfy { isNameCharacter($0) || $0 == 45 || (allowsDot && $0 == 46) }
        }

        private static func isNameCharacter(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
        }
    }

    struct Size: Equatable {
        let rows: Int
        let cols: Int
    }

    struct Shell: Equatable, Sendable {
        let id: String
        let destination: SSHDestination?
        let title: String?

        init(id: String, destination: SSHDestination?, title: String? = nil) {
            self.id = id
            self.destination = destination
            self.title = title
        }
    }

    enum Status: Equatable {
        case running
        case exited(Int?)
        case gone
    }

    enum Frame: Equatable {
        case output(String)
        case replayComplete(cursor: Int)

        init(_ message: URLSessionWebSocketTask.Message) throws {
            switch message {
            case .string(let text):
                self = .output(text)
            case .data(let data):
                // Core sends text for terminal output and a NUL-prefixed JSON cursor after replay.
                guard data.first == 0,
                      let cursor = try? JSONDecoder().decode(Cursor.self, from: data.dropFirst()),
                      cursor.cursor >= 0 else { throw Self.unexpectedFrame }
                self = .replayComplete(cursor: cursor.cursor)
            @unknown default:
                throw Self.unexpectedFrame
            }
        }

        private struct Cursor: Decodable { let cursor: Int }
        private static var unexpectedFrame: OCError { OCError("OpenCode returned an unexpected terminal frame.") }
    }

    let api: OCAPI
    let directory: String
    private var location: [String: String] { OCAPI.location(directory) }

    func create(connectingTo destination: SSHDestination? = nil, title: String) async throws -> String {
        // OpenCode starts its configured shell or runs the SSH executable directly in the selected location.
        var body = Self.createBody(connectingTo: destination)
        body["title"] = .string(title)
        let row = try info(await api.send("POST", "/api/pty", body: body, query: location))
        guard let id = row["id"].string, Self.valid(id) else { throw Self.unexpectedResponse }
        return id
    }

    func createLogin(arguments: [String], title: String) async throws -> String {
        let body: OCValue = ["command": "/usr/bin/env", "args": .array(arguments.map(OCValue.string)), "title": .string(title)]
        let row = try info(await api.send("POST", "/api/pty", body: body, query: location))
        guard let id = row["id"].string, Self.valid(id),
              Self.loginMarker(in: row) == arguments.last else { throw Self.unexpectedResponse }
        return id
    }

    /// Include exited rows: OpenCode keeps them and their replay until removal.
    func loginTerminal(marked marker: String) async throws -> String? {
        let matches = try await inventory().filter { row in
            row["cwd"].string == directory && Self.loginMarker(in: row) == marker
        }
        guard matches.count <= 1 else { throw Self.unexpectedResponse }
        guard let row = matches.first else { return nil }
        guard let id = row["id"].string, Self.valid(id) else { throw Self.unexpectedResponse }
        return id
    }

    static func loginMarker(in row: OCValue) -> String? {
        let args = row["args"].array
        guard row["command"].string == "/usr/bin/env", args.count == 4,
              args[0].string == "/bin/sh", args[1].string == "-c",
              let marker = args[3].string, marker.hasPrefix(loginMarkerPrefix),
              UUID(uuidString: String(marker.dropFirst(loginMarkerPrefix.count))) != nil else { return nil }
        return marker
    }

    static func createBody(connectingTo destination: SSHDestination?) -> OCValue {
        guard let destination else { return [:] }
        // The server's SSH configuration owns host verification, including stricter pinned hosts.
        var arguments: [String] = []
        if let user = destination.user { arguments += ["-l", user] }
        arguments += ["--", destination.host]
        return ["command": "ssh", "args": .array(arguments.map(OCValue.string))]
    }

    func resize(_ id: String, to size: Size) async throws {
        let body: OCValue = ["size": ["rows": .number(Decimal(size.rows)), "cols": .number(Decimal(size.cols))]]
        let row = try info(await api.send("PUT", Self.path(id), body: body, query: location))
        guard row["id"].string == id else { throw Self.unexpectedResponse }
    }

    func status(_ id: String) async throws -> Status {
        do {
            let row = try info(await api.get(Self.path(id), query: location))
            guard row["id"].string == id else { throw Self.unexpectedResponse }
            return row["status"].string == "exited" ? .exited(row["exitCode"].int) : .running
        } catch let error as OCError where error.status == 404 {
            return .gone
        }
    }

    /// Shells that OpenCode still runs in this folder, oldest first.
    func running() async throws -> [Shell] {
        try await inventory().compactMap { row in
            guard let id = row["id"].string, Self.valid(id), row["status"].string == "running",
                  row["cwd"].string == directory, Self.loginMarker(in: row) == nil else { return nil }
            let arguments = row["args"].array.compactMap(\.string)
            let destination = row["command"].string == "ssh" ? SSHDestination(arguments: arguments) : nil
            return Shell(id: id, destination: destination, title: row["title"].string)
        }
    }

    private func inventory() async throws -> [OCValue] {
        let response = try await api.get("/api/pty", query: location)
        guard response["location"]["directory"].string == directory,
              case .array(let rows) = response["data"] else { throw Self.unexpectedResponse }
        return rows
    }

    func remove(_ id: String) async throws {
        do {
            // A retry after a lost response can receive 404 for the same scoped PTY.
            try await api.send("DELETE", Self.path(id), query: location)
        } catch let error as OCError where error.status == 404 {}
    }

    /// OpenCode keeps recent output while a shell runs. `cursor` asks only for what came after it.
    func socketRequest(_ id: String, after cursor: Int? = nil) throws -> URLRequest {
        var query = location
        if let cursor { query["cursor"] = String(cursor) }
        var request = try api.request(Self.path(id) + "/connect", query: query)
        guard let httpURL = request.url, OCAPI.valid(api.baseURL),
              var url = URLComponents(url: httpURL, resolvingAgainstBaseURL: false),
              url.host == URLComponents(url: api.baseURL, resolvingAgainstBaseURL: false)?.host,
              url.port == api.baseURL.port,
              url.scheme == api.baseURL.scheme else {
            throw OCError("The terminal connection address is invalid.")
        }
        url.scheme = httpURL.scheme == "https" ? "wss" : "ws"
        guard let socketURL = url.url else { throw OCError("The terminal connection address is invalid.") }
        request.url = socketURL
        return request
    }

    func socket(_ id: String, after cursor: Int? = nil) throws -> URLSessionWebSocketTask {
        let socket = api.transport.webSocketTask(with: try socketRequest(id, after: cursor))
        socket.maximumMessageSize = 1024 * 1024
        return socket
    }

    private func info(_ response: OCValue) throws -> OCValue {
        let row = response["data"]
        guard response["location"]["directory"].string == directory, row["cwd"].string == directory else {
            throw Self.unexpectedResponse
        }
        return row
    }

    private static func valid(_ id: String) -> Bool {
        id.hasPrefix("pty_") && id.count > 4 && id.utf8.count <= 128 && OCAPI.segment(id) == id
    }

    private static func path(_ id: String) throws -> String {
        guard valid(id) else { throw unexpectedResponse }
        return "/api/pty/" + id
    }

    private static var unexpectedResponse: OCError { OCError("OpenCode did not confirm the terminal in this project.") }
}
