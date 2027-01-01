import Foundation

struct OCSessionPage: Sendable, Equatable {
    let rows: [OCSession]
    let next: String?
    let previous: String?
    var verified = false
}

struct OCHistoryPage: Sendable, Equatable {
    let rows: [OCMessage]
    let next: String?
    let previous: String?

    /// Keep only the known prefix before an overlap. The newer transcript
    /// owns the overlap and any intervening replacements.
    static func merge(previous: [OCMessage], recent: [OCMessage]) -> [OCMessage] {
        let tail = prepend(recent, to: [])
        let ids = Set(tail.map(\.id))
        guard let overlap = previous.firstIndex(where: { ids.contains($0.id) }) else { return tail }
        return prepend(Array(previous[..<overlap]), to: tail)
    }

    static func prepend(_ earlier: [OCMessage], to later: [OCMessage]) -> [OCMessage] {
        var ids = Set(later.map(\.id))
        return Array(earlier.reversed().filter { ids.insert($0.id).inserted }.reversed()) + later
    }
}

struct OCSession: Identifiable, Sendable, Equatable {
    let id: String
    let raw: OCValue

    init(raw: OCValue) throws {
        guard let id = raw["id"].string, !id.isEmpty, raw["title"] == .null || raw["title"].string != nil else {
            throw OCError("OpenCode did not return a session.")
        }
        self.id = id
        self.raw = raw
    }

    var title: String { raw["title"].string ?? "" }
    var directory: String? { raw["location"]["directory"].string }
    var workspaceID: String? { raw["location"]["workspaceID"].string }
    var projectID: String? { raw["projectID"].string }
    var parentID: String? { raw["parentID"].string }
    var agent: String? { raw["agent"].string }
    var outcome: String? { raw["outcome"].string }
    var model: OCValue { raw["model"] }
    var createdAt: Date? { date(raw["time"]["created"]) }
    var updatedAt: Date? { date(raw["time"]["updated"]) }
    var busyAt: Date? { date(raw["time"]["busy"]) }
    var idleAt: Date? { date(raw["time"]["idle"]) }
    var archivedAt: Date? { date(raw["time"]["archived"]) }

    /// The same apart from what every step counts up: its tokens, its cost and the time of its last change.
    func isSame(exceptCounters other: OCSession) -> Bool {
        func rest(_ row: OCSession) -> [String: OCValue] {
            var fields = row.raw.object
            fields["tokens"] = nil
            fields["cost"] = nil
            fields["time"]?["updated"] = .null
            return fields
        }
        return self == other || (id == other.id && rest(self) == rest(other))
    }
}

extension OCSession {
    var displayName: String {
        if !title.isEmpty { return title }
        return directory.map { ($0 as NSString).lastPathComponent } ?? "New conversation"
    }
}

struct OCMessage: Identifiable, Sendable, Equatable {
    struct Inspection: Sendable, Equatable {
        let id: String
        let pictures: [OCMessageAttachment]
    }

    let id: String
    let type: String
    let raw: OCValue
    let inspections: [Inspection]
    let hasConversationToolFiles: Bool

    init(raw: OCValue) throws {
        guard let id = raw["id"].string, !id.isEmpty, let type = raw["type"].string else {
            throw OCError("OpenCode did not return a message.")
        }
        #if os(watchOS)
        let inspections: [Inspection] = []
        #else
        var inspections: [Inspection] = []
        #endif
        var hasConversationToolFiles = false
        if type == "assistant" {
            for (offset, part) in raw["content"].array.enumerated() where part["type"] == "tool" {
                guard let tool = OCToolCard(raw: part), !tool.output.isEmpty else { continue }
                let pictures = tool.inspectionPictures
                #if !os(watchOS)
                if !pictures.isEmpty {
                    inspections.append(Inspection(id: "\(id)-\(offset)", pictures: pictures))
                }
                #else
                _ = offset
                #endif
                // Keep older attachment records even if the client can't render them.
                if !hasConversationToolFiles {
                    hasConversationToolFiles = tool.output.lazy.filter { $0["type"] == "file" }.count > pictures.count
                }
            }
        }
        self.init(id: id, type: type, raw: raw, inspections: inspections, hasConversationToolFiles: hasConversationToolFiles)
    }

    private init(id: String, type: String, raw: OCValue, inspections: [Inspection], hasConversationToolFiles: Bool) {
        self.id = id
        self.type = type
        self.raw = raw
        self.inspections = inspections
        self.hasConversationToolFiles = hasConversationToolFiles
    }

    /// Replace or mask text at its native offsets without parsing any tool files again.
    func replacingTextContent(_ content: [OCValue]) -> OCMessage {
        var updated = raw
        updated["content"] = .array(content)
        return OCMessage(id: id, type: type, raw: updated, inspections: inspections, hasConversationToolFiles: hasConversationToolFiles)
    }

    /// User and system text is top-level. Assistant text and tools appear in `parts`.
    var text: String? { raw["text"].string }
    var createdAt: Date? { date(raw["time"]["created"]) }
    var finish: String? { raw["finish"].string }
    var outcome: String? { raw["outcome"].string }
    var retryAttempt: Int? { raw["retry"]["attempt"].int }

    var parts: [OCMessagePart] {
        raw["content"].array.enumerated().map { offset, part in
            OCMessagePart(id: "\(id)-\(offset)", raw: part)
        }
    }

    var files: [OCMessageAttachment] {
        raw["files"].array.enumerated().compactMap { offset, file in
            OCMessageAttachment(id: "\(id)-file-\(offset)", raw: file)
        }
    }

    /// Whether OpenCode has finished writing it. Only an edit or a revert changes it after that, and both have events.
    var isSettled: Bool {
        switch type {
        case "assistant":
            (finish != nil || raw["error"] != .null) && raw["content"].array.allSatisfy {
                $0["type"] != "tool" || ["completed", "error"].contains($0["state"]["status"].string)
            }
        case "compaction", "shell": raw["status"] != "running"
        default: true
        }
    }
}

extension OCMessage {
    /// A message that still waits its turn keeps its details one level down.
    static func metadata(_ row: OCValue) -> OCValue {
        row["metadata"] == .null ? row["payload"]["metadata"] : row["metadata"]
    }

    /// Unbound's own plugin names the sender. Without it, OpenCode names only a handoff.
    static func agentOrigin(_ row: OCValue) -> (id: String?, name: String?)? {
        let details = OCMessage.metadata(row)
        let sender = details["unbound.from"]
        if sender["kind"].string != nil { return (sender["sessionID"].string, sender["name"].string) }
        return details["sessionOrigin"]["sessionID"].string.map { ($0, nil) }
    }

    static func sentByOwner(_ row: OCValue) -> Bool {
        let details = metadata(row)
        // Older phone adapters marked the authenticated channel, not the owner flag.
        let phone = details["unbound.phone"]
        return details[OCSessionClient.ownerKey].bool == true || details["unbound.quickAction"].bool == true
            || phone == "voice" || phone == "sms"
    }

    static let reactionSource = "unbound-reaction"
    static let reactionKey = "unbound.reaction"
    static func isReaction(_ row: OCValue) -> Bool {
        row["type"] == "synthetic" && metadata(row)["source"] == .string(reactionSource)
    }
    var isReaction: Bool { Self.isReaction(raw) }
    var isOwnerAnswerReaction: Bool { isReaction && Self.metadata(raw)[Self.reactionKey]["answer"].bool == true }
}

struct OCMessagePart: Identifiable, Sendable, Equatable {
    let id: String
    let raw: OCValue

    var type: String { raw["type"].string ?? "" }
    var text: String? { raw["text"].string }
    var tool: OCToolCard? { type == "tool" ? OCToolCard(raw: raw) : nil }
}

struct OCToolCard: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let status: String
    let raw: OCValue

    init?(raw: OCValue) {
        guard let id = raw["id"].string, let name = raw["name"].string, let status = raw["state"]["status"].string else { return nil }
        self.id = id
        self.name = name
        self.status = status
        self.raw = raw
    }

    static func taskReceipt(_ raw: OCValue) -> (id: String, isLaunch: Bool)? {
        let state = raw["state"]
        guard raw["name"].string == "subagent", raw["executed"].bool != true,
              ["running", "completed", "error"].contains(state["status"].string ?? ""),
              case let .object(input) = state["input"],
              let id = state["metadata"]["sessionID"].string, !id.isEmpty else { return nil }
        // OpenCode omits this key for a launch. A supplied ID must match the receipt.
        guard let target = input["sessionID"] else { return (id, true) }
        return target.string == id ? (id, false) : nil
    }

    var input: OCValue { raw["state"]["input"] }
    var output: [OCValue] { raw["state"]["content"].array }
    var error: OCValue { raw["state"]["error"] }

    var files: [OCMessageAttachment] {
        output.enumerated().compactMap { offset, part in
            guard part["type"] == "file" else { return nil }
            return OCMessageAttachment(id: "\(id)-output-\(offset)", raw: part)
        }
    }
}

struct OCQueuedPrompt: Identifiable, Sendable, Equatable {
    let id: String
    let raw: OCValue
    let scopeID: UUID?
    let text: String?
    let files: [OCMessageAttachment]
    var createdAt: Date? { date(raw["time"]["created"]) }
    /// It came from the owner, not another agent.
    var isOwners: Bool { OCMessage.sentByOwner(raw) }
    var isQueued: Bool { raw["delivery"] == "queue" }
    var isHeld: Bool { isOwners && Self.marksHold(raw) }

    static func marksHold(_ row: OCValue) -> Bool {
        row["type"] == "user" && row["delivery"] == "queue" && row["payload"]["metadata"][OCSessionClient.heldKey] == true
    }

    /// The same owner bubble before OpenCode moves the confirmed prompt into history.
    var ownerMessage: OCMessage? {
        guard isOwners else { return nil }
        var message = raw
        message["text"] = raw["payload"]["text"]
        message["files"] = raw["payload"]["files"]
        message["agents"] = raw["payload"]["agents"]
        return try? OCMessage(raw: message)
    }

    init?(raw: OCValue) { self.init(raw: raw, scopeID: nil) }

    init?(raw: OCValue, scopeID: UUID?) {
        guard raw["type"] == "user", let id = raw["id"].string, !id.isEmpty else { return nil }
        self.id = id
        self.raw = raw
        self.scopeID = scopeID
        let payload = raw["payload"]
        text = payload["text"].string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        files = payload["files"].array.enumerated().compactMap { offset, file in
            OCMessageAttachment(id: "\(id)-queued-\(offset)", raw: file)
        }
    }
}

struct OCMessageAttachment: Identifiable, Sendable, Equatable {
    let id: String
    let mimeType: String
    let raw: OCValue

    init?(id: String, raw: OCValue) {
        let uri = raw["uri"].string
        guard let mime = raw["mime"].string ?? uri.flatMap(Self.dataURIType)
                ?? (uri == nil && raw["data"].string == nil ? nil : "application/octet-stream") else { return nil }
        self.id = id
        mimeType = mime
        self.raw = raw
    }

    var name: String? { raw["name"].string }
    var canRead: Bool {
        raw["data"].string != nil || raw["uri"].string.flatMap(Self.dataURIType) != nil || mediaHash != nil
    }

    var inlineData: Data? {
        if let base64 = raw["data"].string, let bytes = Data(base64Encoded: base64) { return bytes }
        guard let uri = raw["uri"].string, let comma = uri.firstIndex(of: ","), uri.hasPrefix("data:") else { return nil }
        let header = uri[..<comma]
        let payload = uri[uri.index(after: comma)...]
        if header.lowercased().hasSuffix(";base64") {
            guard let decoded = String(payload).removingPercentEncoding else { return nil }
            return Data(base64Encoded: decoded)
        }
        return Self.percentDecoded(payload)
    }

    var mediaHash: String? {
        guard let uri = raw["uri"].string, uri.hasPrefix("media:") else { return nil }
        let hash = uri.dropFirst(6)
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(hash)
    }

    private static func dataURIType(_ uri: String) -> String? {
        guard uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") else { return nil }
        let header = uri[uri.index(uri.startIndex, offsetBy: 5)..<comma]
        let type = header.split(separator: ";", omittingEmptySubsequences: false).first ?? ""
        return type.contains("/") ? String(type) : "text/plain"
    }

    private static func percentDecoded(_ payload: Substring) -> Data? {
        var input = payload.utf8.makeIterator()
        var bytes = Data()
        while let byte = input.next() {
            if byte == 37 {
                guard let high = input.next(), let low = input.next(),
                      let upper = hex(high), let lower = hex(low) else { return nil }
                bytes.append(upper * 16 + lower)
            } else {
                bytes.append(byte)
            }
        }
        return bytes
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

struct OCSessionAssetPage: Sendable {
    let rows: [OCSessionAsset]
    let next: String?
}

struct OCSessionAsset: Identifiable, Sendable, Equatable {
    let id: String
    let name: String?
    let type: String
    let mimeType: String
    let blobID: String?
    let bytes: Int?

    init(raw: OCValue, sessionID: String) throws {
        guard raw["sessionID"].string == sessionID, let id = raw["id"].string, !id.isEmpty,
              let type = raw["type"].string, let mime = raw["mime"].string else {
            throw OCError("OpenCode returned an invalid asset for this session.")
        }
        self.id = id
        self.type = type
        self.name = raw["name"].string
        self.mimeType = mime
        self.bytes = raw["bytes"].int
        self.blobID = raw["blobID"].string.flatMap {
            $0.range(of: #"^blob_[0-9a-f]{12}[0-9A-Za-z]{14}$"#, options: .regularExpression) == nil ? nil : $0
        }
    }
}

struct OCPromptFile: Sendable, Equatable {
    let uri: String
    let name: String?
    static let maximumBytes = 20 * 1024 * 1024

    init(data: Data, name: String, mimeType: String) throws {
        guard data.count <= Self.maximumBytes else { throw OCError("OpenCode accepts files up to 20 MiB.") }
        let tokens = mimeType.split(separator: "/", omittingEmptySubsequences: false)
        guard tokens.count == 2, tokens.allSatisfy({ token in
            !token.isEmpty && token.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    || [33, 35, 36, 38, 43, 45, 46, 94, 95].contains(byte)
            }
        }) else { throw OCError("Use a valid media type for the attached file.") }
        self.init(uri: "data:\(mimeType);base64,\(data.base64EncodedString())", name: name)
    }

    /// A file reference is interpreted by OpenCode on the connected server.
    init(uri: String, name: String? = nil) {
        self.uri = uri
        self.name = name
    }

    var encoded: OCValue {
        var fields: [String: OCValue] = ["uri": .string(uri)]
        fields["name"] = name.map(OCValue.string)
        return .object(fields)
    }
}

private func date(_ value: OCValue) -> Date? {
    value.int.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
}
