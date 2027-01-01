import Foundation

/// Plain names for the actions stock OpenCode asks about.
struct OCPermissionAction: Equatable {
    let title: String
    let symbol: String
    /// The connection a tool belongs to, when the tool isn't one of OpenCode's own.
    let source: String?

    init(_ name: String) {
        var source: String?
        (title, symbol) = switch name.lowercased() {
        case "shell", "bash": ("Run a command", "terminal")
        case "edit": ("Edit a file", "pencil")
        case "write": ("Write a file", "doc.badge.plus")
        case "read": ("Read a file", "doc.text")
        case "glob", "grep", "list": ("Search files", "magnifyingglass")
        case "webfetch", "websearch": ("Use the web", "globe")
        case "external_directory": ("Use another folder", "folder")
        case "doom_loop": ("Continue a repeated action", "arrow.clockwise")
        case "subagent", "task": ("Start a task", "person.2")
        case "execute": ("Run tools", "wrench.and.screwdriver")
        case "imessage-send_send_message": ("Send a text message", "message")
        case "generate_image": ("Make a picture", "photo")
        case "generate_video": ("Make a video", "film")
        case "artifact_publish": ("Put an artifact on the web", "globe")
        case "": ("Approve an action", "hand.raised")
        default: (Self.tool(name, source: &source), "hand.raised")
        }
        self.source = source
    }

    /// OpenCode names a connected tool "connection_tool_name".
    private static func tool(_ name: String, source: inout String?) -> String {
        let parts = name.split(separator: "_", maxSplits: 1)
        guard parts.count == 2 else { return "Use \(name)" }
        source = String(parts[0])
        let words = parts[1].replacing("_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// What a task waits on, in one line: "Run a command: git status".
    func summary(resources: OCValue) -> String {
        guard let first = resources.array.first?.string?
            .split(whereSeparator: \.isNewline).first, first != "*" else { return title }
        return "\(title): \(first)"
    }
}
