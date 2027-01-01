import Foundation

/// A connected service can ask something while one of its tools runs, such as Google before it trashes a file.
/// OpenCode keeps that question under a session called "global", with the folder but not the conversation, so this finds
/// the conversation whose call is waiting.
enum OCServiceQuestion {
    static let owner = "global"

    /// The services and scripts this conversation waits for now, by tool name.
    static func waitingCalls(in rows: [OCMessage]) -> [String] {
        guard let reply = rows.last(where: { $0.type == "assistant" }) else { return [] }
        return reply.parts.flatMap { part -> [String] in
            let state = part.raw["state"]
            guard part.type == "tool", state["status"].string == "running", let name = part.raw["name"].string else { return [] }
            guard name == "execute" else { return [name] }
            return state["metadata"]["toolCalls"].array.compactMap(OCInnerCall.init).filter(\.running).map(\.tool)
        }
    }

    /// Where a question for this conversation can wait: its own folder, and those its helpers work in.
    static func folders(of session: OCSession, helpers: [OCSession]) -> Set<String> {
        Set(([session] + helpers).compactMap { $0.directory ?? session.directory }.filter { !$0.isEmpty })
    }

    /// OpenCode names only the folder and the service. While another conversation works in the same folder,
    /// the question can be that one's.
    static func mayBelongElsewhere(_ form: OCValue, shownIn session: OCSession, sessions: [OCSession], active: Set<String>) -> Bool {
        guard form["sessionID"].string == owner, let folder = form["location"]["directory"].string else { return false }
        let candidates = active.subtracting([session.id, session.parentID].compactMap { $0 })
        var unknown = candidates
        for other in sessions where candidates.contains(other.id) {
            if other.parentID != session.id {
                guard let directory = other.directory, !directory.isEmpty else { continue }
                if directory == folder { return true }
            }
            unknown.remove(other.id)
        }
        return !unknown.isEmpty
    }

    /// The questions in a folder that belong to one of these calls. A conversation whose helpers are working takes them all.
    static func pick(from forms: [OCValue], calls: [String], helping: Bool, directory: String) -> [OCValue] {
        forms.filter { form in
            guard form["sessionID"].string == owner, form["metadata"]["kind"].string == "mcp-elicitation" else { return false }
            if helping { return true }
            guard let server = form["metadata"]["server"].string else { return false }
            return calls.contains { plain($0).hasPrefix(plain(server) + "_") }
        }.map { shown($0, directory: directory) }
    }

    /// OpenCode names a tool after its service, joined with an underscore, or with a dot inside a script.
    private static func plain(_ name: String) -> String {
        String(name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
    }

    /// Reapplies what the folder read added after a global question is loaded again from the server.
    static func reloaded(_ form: OCValue, sessionID: String, directory: String?) -> OCValue {
        if sessionID == owner, let directory, !directory.isEmpty {
            return shown(form, directory: directory)
        }
        guard let directory, !directory.isEmpty, form["location"]["directory"].string == nil else { return form }
        var row = form.object
        row["location"] = ["directory": .string(directory)]
        return .object(row)
    }

    /// The service's own words are the question. OpenCode's title only says that there is one.
    static func shown(_ form: OCValue, directory: String) -> OCValue {
        var row = form.object
        row["location"] = ["directory": .string(directory)]
        let message = (form["metadata"]["message"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .object(row) }
        if message.count <= 160, !message.contains("\n") {
            row["title"] = .string(message)
        } else if case .object(var first)? = form["fields"].array.first {
            first["description"] = .string([message, first["description"]?.string].compactMap { $0 }.joined(separator: "\n\n"))
            row["fields"] = .array([.object(first)] + form["fields"].array.dropFirst())
        }
        return .object(row)
    }
}
