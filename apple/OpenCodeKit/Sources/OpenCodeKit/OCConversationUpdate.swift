import Foundation

/// Display what the native event actually changed. A location receipt
/// describes where the conversation works, not a publish or file operation.
struct OCConversationUpdate: Sendable {
    private(set) var title: String
    private(set) var icon: String
    private(set) var detail: String
    private(set) var fields: [(String, String)]
    let technical: [(String, String)]

    init?(_ message: OCMessage, sessions: [OCSession], agents: [OCModelAgent] = []) {
        let raw = message.raw
        let previous = raw["previous"]
        switch message.type {
        case "location-switched":
            let from = Folder(previous, sessions)
            let to = Folder(raw, sessions)
            icon = "folder"
            if from.path != nil && from.path == to.path && from.workspace != to.workspace {
                title = to.name.map { "Switched workspace in \($0)" } ?? "Switched to another workspace"
                detail = "The conversation is using a different workspace for the same folder."
            } else if from.path != nil && from.path == to.path && from.subpath != to.subpath {
                title = to.subpath.map { "Now working in \($0)" } ?? "Returned to the project folder"
                detail = "The working location changed within this project."
            } else if let old = from.name, let new = to.name, old != new {
                title = "Switched folders from \(old) to \(new)"
                detail = "File searches and commands in this conversation now start in \(new)."
            } else if let new = to.name {
                title = from.name == new && from.path != to.path ? "Switched to another \(new) folder" : "Now working in \(new)"
                detail = "This sets the starting folder for file searches and commands in this conversation."
            } else {
                title = "Switched the folder used for project work"
                detail = "OpenCode recorded the working location without a project name. You can see the paths in Technical details."
            }
            fields = [("Previous folder", from.label), ("New folder", to.label)]
            technical = [("Previous path", from.path ?? ""), ("New path", to.path ?? ""),
                         ("Previous workspace", from.workspace ?? ""), ("New workspace", to.workspace ?? "")]
        case "model-switched":
            let old = OCModelReference(native: previous)
            let current = OCModelReference(native: raw["model"])
            icon = "cpu"
            if let old, let current, old.key == current.key, old.variant != current.variant {
                title = "Changed reasoning effort to " + (current.variant ?? "default")
                detail = "The model stays the same. The new effort setting applies to subsequent replies."
            } else {
                title = current.map { "Now using " + Self.modelName($0) } ?? "Switched the model for replies"
                detail = "This conversation will use the selected model for new replies."
            }
            fields = [("Previous model", old.map(Self.modelName) ?? ""), ("New model", current.map(Self.modelName) ?? "")]
            technical = [("Previous model ID", old?.key ?? ""), ("New model ID", current?.key ?? "")]
        case "agent-switched":
            let new = raw["agent"].string.map { OCModelAgent.displayTitle(for: $0, in: agents) }
            let old = previous.string.map { OCModelAgent.displayTitle(for: $0, in: agents) }
            title = new.map { "Switched to the \($0) agent" } ?? "Switched the agent for this conversation"
            icon = "person.crop.circle"
            detail = "The selected agent’s instructions and tool permissions apply to new requests."
            fields = [("Previous agent", old ?? ""), ("New agent", new ?? "")]
            technical = []
        default:
            return nil
        }
    }

    /// The fallback plugin knows why it changed the model, and what the owner calls each one.
    func explained(by change: OCFallbackChange) -> Self {
        var result = self
        result.title = change.title
        result.icon = "arrow.left.arrow.right"
        result.detail = change.detail ?? String(localized: "This conversation uses its own model again.")
        result.fields = [("Previous model", change.fromName), ("New model", change.toName)]
        return result
    }

    private static func modelName(_ model: OCModelReference) -> String {
        let id = model.modelID
        let name: String
        if id.hasPrefix("gpt-") {
            let tokens = id.split(separator: "-")
            name = (["GPT-" + String(tokens.dropFirst().first ?? "")] + tokens.dropFirst(2).map { $0.capitalized })
                .joined(separator: " ")
        } else { name = id }
        return name + (model.variant.map { " · " + $0.capitalized } ?? "")
    }

    private struct Folder {
        let path, workspace, subpath, name: String?
        var label: String {
            guard path != nil else { return "" }
            return [name ?? "Unnamed project folder", subpath].compactMap { $0 }.joined(separator: " › ")
        }
        init(_ row: OCValue, _ sessions: [OCSession]) {
            let directory = row["location"]["directory"].string
            let workspaceID = row["location"]["workspaceID"].string
            path = directory
            workspace = workspaceID
            subpath = row["subpath"].string.flatMap { $0.isEmpty ? nil : $0 }
            guard let directory else { name = nil; return }
            let owners = sessions.filter {
                $0.isSidebarChannel && $0.archivedAt == nil && $0.directory == directory && $0.workspaceID == workspaceID
            }
            let leaf = (directory as NSString).lastPathComponent
            let label = owners.count == 1 ? owners[0].sidebarTitle : leaf
            let opaque = UUID(uuidString: label) != nil || (label.count >= 16 && label.allSatisfy(\.isHexDigit))
            name = label.isEmpty || opaque ? nil : label
        }
    }
}
