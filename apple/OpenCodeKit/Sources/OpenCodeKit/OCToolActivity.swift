import Foundation

/// One action a script ran. In code mode OpenCode records these inside the
/// `execute` step, in the order they happened.
struct OCInnerCall: Equatable, Sendable {
    let tool: String
    let status: String
    let input: OCValue

    init?(raw: OCValue) {
        guard let tool = raw["tool"].string ?? raw["name"].string else { return nil }
        self.tool = tool
        status = raw["status"].string ?? "completed"
        input = raw["input"]
    }

    var failed: Bool { status == "error" || status == "failed" }
    var running: Bool { status == "running" || status == "streaming" }
    var completed: Bool { status == "completed" }

    var title: String {
        let words = OCActionWords(tool)
        if completed { return words.done }
        if running { return words.working }
        // Anything else, such as "interrupted" after Stop, never finished.
        return failed ? "Couldn’t " + words.problem : "Didn’t " + words.problem
    }

    /// The file, command or address this action was given, for the opened step.
    var subject: String? {
        let fields = ["description", "command", "path", "filePath", "pattern", "url", "query", "title", "name"]
        return fields.lazy.compactMap { input[$0].string }.first { !$0.isEmpty }
    }
}

/// How one kind of action reads while it runs, when it is done and when it fails.
struct OCActionWords: Equatable, Sendable {
    let working, done, problem: String
    /// Used when a script did this several times; # is the count.
    var many: String?

    init(_ working: String, _ done: String, _ problem: String, many: String? = nil) {
        self.working = working
        self.done = done
        self.problem = problem
        self.many = many
    }

    /// The tool's own name, without the prefix that OpenCode adds.
    static func action(_ tool: String) -> String {
        ["opencode_", "opencode."].first { tool.hasPrefix($0) }.map { String(tool.dropFirst($0.count)) } ?? tool
    }

    init(_ tool: String) {
        let action = Self.action(tool)
        self = switch action {
        case "unbound_project_read_thread":
            .init("Opening a project conversation", "Read a project conversation", "open a project conversation",
                  many: "Read # project conversations")
        case "unbound_project_list_threads":
            .init("Finding project conversations", "Checked project conversations", "list project conversations")
        case "unbound_list_models":
            .init("Checking available models", "Checked available models", "list available models")
        case "webfetch", "fetch":
            .init("Reading a webpage", "Read a webpage", "open a webpage", many: "Read # webpages")
        case "websearch":
            .init("Searching the web", "Searched the web", "search the web")
        case "read":
            .init("Reading a file", "Read a file", "read the file", many: "Read # files")
        case "write":
            .init("Saving a file", "Saved a file", "save the file", many: "Saved # files")
        case "edit", "multiedit", "patch", "apply_patch":
            .init("Making changes", "Applied changes", "apply the changes", many: "Changed # files")
        case "glob", "grep", "list", "codesearch":
            .init("Searching project files", "Searched project files", "search project files")
        case "skill":
            .init("Loading a skill", "Loaded a skill", "load the skill", many: "Loaded # skills")
        case "subagent":
            .init("Checking on a task", "Checked on a task", "complete a task request", many: "Checked on # tasks")
        case "react":
            .init("Reacting to your message", "Reacted to your message", "react to your message")
        case "update_message":
            .init("Updating an earlier message", "Updated an earlier message", "update an earlier message")
        case "todowrite":
            .init("Updating the checklist", "Updated the checklist", "update the checklist")
        case "bash", "shell":
            .init("Running a command", "Ran a command", "run a command", many: "Ran # commands")
        case "artifact_create":
            .init("Creating an artifact", "Created an artifact", "create the artifact", many: "Created # artifacts")
        case "artifact_update":
            .init("Updating an artifact", "Updated an artifact", "update the artifact", many: "Updated # artifacts")
        case "composio.COMPOSIO_SEARCH_TOOLS", "composio.COMPOSIO_SEARCH_SKILLS", "unbound_duet_tool_search", "search":
            .init("Checking available tools", "Checked available tools", "check available tools")
        case _ where action.contains(".") || action.hasPrefix("mcp_"):
            .init("Using a connection", "Used a connection", "complete a request through a connection")
        default:
            .init("Working", "Work details", "finish a step")
        }
    }
}

extension OCToolCard {
    /// The direct QA tool returns picture attachments for inspection, not as a deliverable.
    /// Execute flattens its files, so even a nested look is not enough evidence to hide them.
    var artifactLookPictures: [OCMessageAttachment] {
        guard name == "artifact_look", status == "completed" else { return [] }
        return files.filter { OCMediaItem.attachment($0).isPicture }
    }

    var conversationFiles: [OCMessageAttachment] {
        let files = files
        guard !files.isEmpty else { return files }
        let pictures = Set(inspectionPictures.map(\.id))
        return pictures.isEmpty ? files : files.filter { !pictures.contains($0.id) }
    }

    var innerCalls: [OCInnerCall] {
        name == "execute" ? raw["state"]["metadata"]["toolCalls"].array.compactMap(OCInnerCall.init) : []
    }

    var activityTitle: String { activityTitle(tasks: []) }

    /// Tool output and command lines stay in the receipt.
    func activityTitle(tasks: [OCSession]) -> String {
        let calls = innerCalls
        if inProgress, let call = calls.last(where: \.running) ?? calls.last {
            return OCActionWords(call.tool).working
        }
        if calls.count > 1 || calls.count == 1 && scriptStopped { return Self.summary(calls, stopped: scriptStopped) }
        let words = OCActionWords(calls.first?.tool ?? name)
        if activityFailed { return "Couldn’t " + words.problem }
        if inProgress { return words.working }
        if status == "completed", let receipt = Self.taskReceipt(raw), receipt.isLaunch {
            if let task = tasks.first(where: { $0.id == receipt.id }), !task.title.isEmpty { return "Started \(task.title)" }
            if let description = input["description"].string, !description.isEmpty { return "Started \(description)" }
            return "Started a task"
        }
        return status == "completed" ? words.done : "View activity"
    }

    /// "Read 2 files, applied changes and ran a command": what a script did,
    /// in the order it began each kind of action, then what it couldn’t do.
    static func summary(_ calls: [OCInnerCall], stopped: Bool) -> String {
        var kinds: [(words: OCActionWords, calls: [OCInnerCall])] = []
        for call in calls where call.completed {
            let words = OCActionWords(call.tool)
            if let index = kinds.firstIndex(where: { $0.words == words }) { kinds[index].calls.append(call) }
            else { kinds.append((words, [call])) }
        }
        var parts = kinds.map { kind in
            // Reading or changing one file twice is still one file.
            let places = kind.calls.map { $0.input["path"].string ?? $0.input["filePath"].string }
            let count = places.contains(nil) ? kind.calls.count : Set(places).count
            guard count > 1, let many = kind.words.many else { return kind.words.done }
            return many.replacingOccurrences(of: "#", with: String(count))
        }
        if parts.count > 3 { parts = Array(parts.prefix(3)) + ["did \(parts.count - 3) more"] }
        if let failure = calls.last(where: \.failed) {
            parts.append("couldn’t " + OCActionWords(failure.tool).problem)
        } else if stopped {
            parts.append("couldn’t finish")
        }
        guard let first = parts.first else { return "Work details" }
        let rest = parts.dropFirst().map { $0.prefix(1).lowercased() + $0.dropFirst() }
        let start = first.prefix(1).uppercased() + first.dropFirst()
        guard let last = rest.last else { return start }
        return ([start] + rest.dropLast()).joined(separator: ", ") + " and " + last
    }

    /// Why a script stopped, from the few reasons OpenCode words itself.
    /// Anything else could be private output, so it stays in the details.
    var scriptProblem: String? {
        guard scriptStopped else { return nil }
        let text = output.compactMap { $0["text"].string }.joined(separator: "\n")
        // A script can also return this name in ordinary text, so only its own error counts.
        if text.hasPrefix("Error: Permission.DeclinedError") { return "Permission was declined." }
        if text.hasPrefix("Error: Permission denied: ") { return "Your permission settings don’t allow this." }
        if text.hasPrefix("Error: File not found: ") { return "A file couldn’t be found." }
        return nil
    }
}
