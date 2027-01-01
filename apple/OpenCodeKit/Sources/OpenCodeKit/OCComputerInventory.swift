import Foundation

struct OCComputerInventory: Sendable {
    let api: OCAPI

    func version() async throws -> String {
        let info = try await api.get("/api/info")
        guard let version = info["version"].string, !version.isEmpty else {
            throw OCError("OpenCode didn’t report its version.")
        }
        return version
    }

    private struct MachineLinkingDisabled: Error {}

    func machineStatus() async -> OCInventoryResult<[OCComputerMachine]>? {
        await Self.read(machines)
    }

    private func machines() async throws -> [OCComputerMachine] {
        let request = try api.request("/api/experimental/machine")
        let (bytes, response) = try await api.transport.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw OCError("OpenCode didn’t return a computer list.")
        }
        if response.statusCode == 403,
           let error = try? JSONDecoder().decode(OCValue.self, from: bytes),
           error["_tag"].string == "ForbiddenError",
           error["message"].string == "Machines are disabled; enable experimental.machines" {
            throw MachineLinkingDisabled()
        }
        guard response.statusCode == 200 else {
            throw OCError("OpenCode couldn’t list linked computers.", status: response.statusCode)
        }
        return try OCComputerMachine.rows(JSONDecoder().decode(OCValue.self, from: bytes))
    }

    /// An interrupted read has no status to publish. URLSession can also
    /// report cancellation without the enclosing view task being cancelled.
    static func read<Value: Sendable>(_ action: @Sendable () async throws -> Value) async -> OCInventoryResult<Value>? {
        guard !Task.isCancelled else { return nil }
        do {
            let value = try await action()
            return Task.isCancelled ? nil : .available(value)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
            if error is MachineLinkingDisabled { return .unavailable }
            if let status = (error as? OCError)?.status, [404, 405, 501].contains(status) { return .unavailable }
            return .failed
        }
    }

    func jobs(sessionID: String) async throws -> [OCComputerJob] {
        let response = try await api.get("/api/experimental/job", query: [
            "sessionID": sessionID,
            "kind": "shell"
        ])
        return try OCComputerJob.rows(response, sessionID: sessionID)
    }

    /// Ends the command and whatever it started. OpenCode ignores a job that already finished.
    func stop(_ job: OCComputerJob) async throws {
        _ = try await api.send("POST", "/api/experimental/job/" + OCAPI.segment(job.id) + "/cancel")
    }
}

struct OCComputerMachine: Identifiable, Sendable {
    enum State: String, Sendable {
        case unpaired, offline, online, incompatible

        var label: String {
            switch self {
            case .unpaired: "Waiting to pair"
            case .offline: "Offline"
            case .online: "Online"
            case .incompatible: "Incompatible worker"
            }
        }
    }

    let id: String
    let state: State
    let platform: String?
    let version: String?

    static func rows(_ response: OCValue) throws -> [Self] {
        guard case .array(let rows) = response["data"] else {
            throw OCError("OpenCode returned an invalid computer list.")
        }
        let machines = try rows.map(Self.init)
        guard Set(machines.map(\.id)).count == machines.count else {
            throw OCError("OpenCode returned duplicate computer names.")
        }
        return machines.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private init(_ row: OCValue) throws {
        guard let id = row["id"].string, !id.isEmpty,
              let type = row["status"]["type"].string, let state = State(rawValue: type) else {
            throw OCError("OpenCode returned an invalid linked computer.")
        }
        self.id = id
        self.state = state
        let status = row["status"]
        if state == .online, let os = status["os"].string, let arch = status["arch"].string {
            let operatingSystem = switch os {
            case "darwin", "macos": "macOS"
            case "linux": "Linux"
            case "windows", "win32": "Windows"
            default: os
            }
            platform = [operatingSystem, arch].filter { !$0.isEmpty }.joined(separator: " · ")
            version = status["version"].string
        } else {
            platform = nil
            version = nil
        }
    }
}

struct OCComputerJob: Identifiable, Sendable {
    enum State: String, Sendable {
        case running, completed, error, cancelled

        var label: String {
            switch self {
            case .running: "Running"
            case .completed: "Completed"
            case .error: "Failed"
            case .cancelled: "Cancelled"
            }
        }
    }

    let id: String
    let title: String
    let state: State
    private let started: Decimal
    var startedAt: Date { Date(timeIntervalSince1970: NSDecimalNumber(decimal: started).doubleValue / 1000) }

    static func rows(_ response: OCValue, sessionID: String) throws -> [Self] {
        guard case .array(let rows) = response["data"] else {
            throw OCError("OpenCode returned an invalid job list.")
        }
        let jobs = try rows.map { try Self($0, sessionID: sessionID) }
        guard Set(jobs.map(\.id)).count == jobs.count else {
            throw OCError("OpenCode returned duplicate job IDs.")
        }
        return jobs.sorted { ($0.started, $0.id) > ($1.started, $1.id) }
    }

    private init(_ row: OCValue, sessionID: String) throws {
        guard row["sessionID"].string == sessionID, row["kind"].string == "shell",
              let id = row["id"].string, !id.isEmpty,
              let status = row["status"].string, let state = State(rawValue: status),
              case .number(let started) = row["time"]["started"] else {
            throw OCError("OpenCode returned an invalid shell job for this conversation.")
        }
        self.id = id
        self.state = state
        self.started = started
        title = row["title"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "Shell command"
    }
}

/// Use only an unambiguous host from an existing SSH-backed MCP command.
/// The SSH screen always shows the destination before starting a new PTY.
/// Never forward the MCP command, environment, or any SSH flags to Terminal.
enum OCComputerSSH {
    static func destinations(from config: OCInventoryResult<[OCValue]>?) -> [String: OCPty.SSHDestination] {
        guard let entries = config?.value else { return [:] }
        return destinations(in: entries)
    }

    static func destinations(in entries: [OCValue]) -> [String: OCPty.SSHDestination] {
        var destinations: [String: OCPty.SSHDestination] = [:]
        var seen = Set<String>()
        for entry in entries {
            for (name, definition) in entry["info"]["mcp"]["servers"].object {
                guard seen.insert(name).inserted else {
                    destinations[name] = nil
                    continue
                }
                guard definition["type"] == "local", definition["disabled"].bool != true else { continue }
                let command = definition["command"].array
                guard let binary = command.first?.string, ["ssh", "/usr/bin/ssh"].contains(binary) else { continue }
                var rest = command.dropFirst()
                if rest.first?.string == "-T" { rest = rest.dropFirst() }
                if rest.first?.string == "--" { rest = rest.dropFirst() }
                guard rest.count > 1, let alias = rest.first?.string,
                      let destination = OCPty.SSHDestination(host: alias), destination.host == alias else { continue }
                destinations[name] = destination
            }
        }
        return destinations
    }
}
