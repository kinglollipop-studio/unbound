import Foundation

/// One non-interactive command on the OpenCode server, through its own shell service.
/// Commands belong to a location and keep running when this device goes away.
struct OCServerCommand: Sendable {
    let api: OCAPI
    let directory: String

    struct Run: Sendable, Equatable {
        let id: String
        let running: Bool
        let exit: Int?
        let metadata: OCValue

        init?(_ row: OCValue) {
            guard let id = row["id"].string, id.hasPrefix("sh_"), let status = row["status"].string else { return nil }
            self.id = id
            running = status == "running"
            exit = row["exit"].int
            metadata = row["metadata"]
        }
    }
    struct Result: Sendable, Equatable {
        let exit: Int?
        let output: String
        var succeeded: Bool { exit == 0 }
    }

    private var location: [String: String] { OCAPI.location(directory) }
    private static func path(_ id: String) -> String { "/api/shell/" + OCAPI.segment(id) }

    /// A timeout of zero lets the command take as long as it needs.
    func start(_ command: String, metadata: OCValue = [:], timeout: Duration = .zero) async throws -> Run {
        let limit = Int(timeout.components.seconds) * 1_000
        let body: OCValue = ["command": .string(command), "metadata": metadata, "timeout": .number(Decimal(limit))]
        let reply = try await api.send("POST", "/api/shell", body: body, query: location)
        guard let run = Run(reply["data"]) else { throw OCError("OpenCode didn’t start this on the server.") }
        return run
    }

    func running() async throws -> [Run] {
        try await api.get("/api/shell", query: location)["data"].array.compactMap(Run.init)
    }

    func state(_ id: String) async throws -> Run {
        guard let run = Run(try await api.get(Self.path(id), query: location)["data"]) else {
            throw OCError("OpenCode returned an unexpected response for this request.")
        }
        return run
    }

    /// What the command printed after a cursor, and the cursor to continue from.
    func output(_ id: String, after start: Int = 0) async throws -> (text: String, cursor: Int) {
        var text = "", cursor = start
        while true {
            let page = try await api.get(Self.path(id) + "/output",
                                         query: location.merging(["cursor": String(cursor)]) { _, new in new })["data"]
            text += page["output"].string ?? ""
            guard let next = page["cursor"].int, let size = page["size"].int, next > cursor else { return (text, cursor) }
            cursor = next
            if next >= size { return (text, cursor) }
        }
    }

    func stop(_ id: String) async throws {
        try await api.send("DELETE", Self.path(id), query: location)
    }

    /// Wait for a short command. Leaving early stops it. OpenCode keeps what a command printed in a file on the
    /// server, so one that runs again and again shouldn’t leave it there.
    func run(_ command: String, timeout: Duration = .seconds(60), keepsOutput: Bool = true) async throws -> Result {
        let started = try await start(command, timeout: timeout)
        do {
            var wait = 150
            var current = started
            while current.running {
                try await Task.sleep(for: .milliseconds(wait))
                wait = min(wait * 2, 1_000)
                current = try await state(started.id)
            }
            let text = try await output(started.id).text
            if !keepsOutput { try? await stop(started.id) }
            return Result(exit: current.exit, output: text)
        } catch {
            if Task.isCancelled { Task { try? await stop(started.id) } }
            throw error
        }
    }

    /// One shell word, whatever it contains.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
