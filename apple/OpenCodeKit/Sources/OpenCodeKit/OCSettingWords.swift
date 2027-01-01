import Foundation

/// Plain names for what is inside a setting, in the order the page shows them.
enum OCSettingWords {
    private struct Word {
        let name: String
        let title: LocalizedStringResource
        var note: LocalizedStringResource?

        init(_ name: String, _ title: LocalizedStringResource, _ note: LocalizedStringResource? = nil) {
            self.name = name
            self.title = title
            self.note = note
        }
    }

    private static let words: [Word] = [
        Word("disabled", "Use it"),
        Word("type", "Kind"),
        Word("name", "Name"),
        Word("description", "What it is for"),
        Word("action", "Action"),
        Word("resource", "Applies to", "A star stands for anything"),
        Word("effect", "Answer"),
        Word("mode", "Used by"),
        Word("model", "Model"),
        Word("system", "Instructions"),
        Word("template", "What it says"),
        Word("agent", "Agent"),
        Word("subagent", "Run as a task", "The chat stays free while it works"),
        Word("subtask", "Run as a task (older name)"),
        Word("steps", "Most steps in one turn"),
        Word("color", "Color", "Such as #4F7CAC"),
        Word("hidden", "Show in lists"),
        Word("repository", "Repository"),
        Word("branch", "Branch"),
        Word("url", "Address"),
        Word("command", "Command"),
        Word("cwd", "Start in this folder"),
        Word("directory", "Folder"),
        Word("path", "Path"),
        Word("provider", "Service"),
        Word("package", "Package"),
        Word("extensions", "File types"),
        Word("ignore", "Leave out", "A folder, or a pattern such as **/*.log"),
        Word("auto", "Shorten by itself", "When the model is nearly full"),
        Word("background", "Prepare ahead", "Smoother, and uses some extra tokens"),
        Word("keep", "Kept as they are"),
        Word("tokens", "Newest messages"),
        Word("buffer", "Room to keep free"),
        Word("max_lines", "Lines"),
        Word("max_bytes", "Size"),
        Word("image", "Pictures"),
        Word("auto_resize", "Make large pictures smaller"),
        Word("max_width", "Largest width"),
        Word("max_height", "Largest height"),
        Word("max_base64_bytes", "Largest size"),
        Word("prompt", "Message it sends"),
        Word("interval", "How often"),
        Word("duration", "For how long"),
        Word("servers", "Connections"),
        Word("timeout", "How long to wait"),
        Word("startup", "To connect"),
        Word("catalog", "For the list of tools"),
        Word("execution", "For an answer"),
        Word("headerTimeout", "For the first sign of an answer"),
        Word("chunkTimeout", "Between parts of an answer"),
        Word("headers", "Sent with every request"),
        Word("environment", "Environment"),
        Word("env", "Environment"),
        Word("identity", "Company sign-in"),
        Word("oauth", "Sign-in"),
        Word("client_id", "Client ID"),
        Word("client_secret", "Client secret"),
        Word("issuer", "Sign-in address"),
        Word("scope", "What it may use"),
        Word("token", "Token to send"),
        Word("callback_port", "Port for coming back"),
        Word("redirect_uri", "Address for coming back"),
        Word("auth_server_metadata_url", "Address with sign-in details"),
        Word("codemode", "Use from code", "Agents can call these tools in small programs"),
        Word("protocol", "Protocol"),
        Word("pool", "Share between projects"),
        Word("permissions", "Permissions"),
        Word("request", "Extra for the model"),
        Word("models", "Models"),
        Word("settings", "Connection"),
        Word("baseURL", "Address"),
        Word("apiKey", "Key"),
        Word("canonical", "Same as provider"),
        Word("discovery", "Find models by itself"),
        Word("format", "Kind of list"),
        Word("transport", "Transport"),
        Word("encoding", "Compression"),
        Word("tls", "Certificate"),
        Word("cert", "Certificate file"),
        Word("key", "Key file"),
        Word("passphrase", "Passphrase"),
        Word("modelID", "Name at the provider"),
        Word("family", "Family"),
        Word("releaseDate", "Released", "Such as 2026-12-23"),
        Word("limit", "Limits"),
        Word("context", "Context window"),
        Word("input", "Input"),
        Word("output", "Output"),
        Word("capabilities", "What it can do"),
        Word("tools", "Use tools"),
        Word("freeform", "Free-form tools"),
        Word("temperature", "Change its temperature"),
        Word("reasoning", "Think first"),
        Word("supported", "Can think first"),
        Word("toggle", "Can be switched off"),
        Word("effort", "Effort levels"),
        Word("budget", "Thinking budget"),
        Word("min", "Smallest"),
        Word("max", "Largest"),
        Word("variants", "Effort levels"),
        Word("id", "Name"),
        Word("cost", "Price"),
        Word("tier", "Applies above"),
        Word("size", "Tokens"),
        Word("cache", "Cache"),
        Word("read", "Read"),
        Word("write", "Write"),
        Word("ttl", "Keep for", "Such as 5m or 1h"),
        Word("warming", "Keep warm"),
        Word("compaction", "Shortening"),
        Word("compatibility", "Compatibility"),
        Word("reasoningField", "Field with its thinking"),
        Word("requireReasoning", "Send its thinking back"),
        Word("maxTokensField", "Field for the longest answer"),
        Word("requireFinishReason", "Expect a reason at the end"),
        Word("requireAssistantAfterTool", "Expect an answer after each tool"),
        Word("supportsPromptCacheKey", "Accepts cache keys"),
        Word("streamUsage", "Reports usage while writing"),
        Word("cacheFormat", "Cache format"),
        Word("requireSignature", "Expect signed thinking"),
        Word("supportsThinkingBlockBinding", "Ties thinking to tools"),
        Word("supportsEffortUpdates", "Effort can change in a chat"),
        Word("supportsSystemUpdates", "Instructions can change in a chat"),
        Word("mediaInput", "How it takes pictures"),
        Word("realtime", "Live voice"),
        Word("transports", "Transports"),
        Word("auth", "Sign-in"),
        Word("options", "Options"),
        Word("initialization", "Start options"),
        Word("body", "Extra fields")
    ]

    private static let positions = Dictionary(words.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { first, _ in first })

    /// The same name can mean something else inside another setting.
    private static func special(_ name: String, in parent: String?) -> LocalizedStringResource? {
        switch (parent, name) {
        case ("cost", "input"), ("cost", "output"): name == "input" ? "Price to read" : "Price to write"
        case ("capabilities", "input"): "Can take"
        case ("capabilities", "output"): "Can make"
        case ("limit", "input"): "Longest input"
        case ("limit", "output"): "Longest answer"
        case ("servers", "headers"): "Sign-in keys and headers"
        case ("servers", "type"), ("discovery", "path"): name == "type" ? "Runs" : "Address on the server"
        case ("providers", "env"): "Environment variables with the key"
        default: nil
        }
    }

    static func sorted(_ names: [String]) -> [String] {
        names.sorted { (positions[$0] ?? .max, $0) < (positions[$1] ?? .max, $1) }
    }

    static func title(_ name: String, in parent: String?) -> String {
        if let special = special(name, in: parent) { return String(localized: special) }
        if let position = positions[name] { return String(localized: words[position].title) }
        return plain(name)
    }

    static func note(_ name: String) -> String? {
        positions[name].flatMap { words[$0].note }.map { String(localized: $0) }
    }

    /// "maxTokens" and "max_tokens" become "Max tokens".
    static func plain(_ name: String) -> String {
        var text = ""
        for character in name {
            if character == "_" || character == "-" || character == "." { text += " " }
            else if character.isUppercase, let last = text.last, last.isLowercase { text += " " + character.lowercased() }
            else { text.append(character) }
        }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    static func branch(_ schema: OCValue, tags: [String: OCValue], besides objects: Bool) -> String {
        if let type = tags["type"]?.string { return choice(type, of: "type") }
        if tags["disabled"] == .bool(true) { return String(localized: "Off") }
        if let supported = tags["supported"]?.bool { return supported ? String(localized: "Yes") : String(localized: "No") }
        let names = schema["properties"].object
        switch schema["type"].string {
        case "string":
            if schema["pattern"].string?.contains("%") == true { return String(localized: "Percentage") }
            return objects ? String(localized: "Short form") : String(localized: "My choice")
        case "integer": return String(localized: "Tokens")
        case "number": return String(localized: "My choice")
        case "array": return String(localized: "Several")
        default:
            if names["repository"] != nil { return String(localized: "Repository") }
            if names["path"] != nil { return String(localized: "Folder") }
            if names["package"] != nil { return String(localized: "With options") }
            return String(localized: "My choice")
        }
    }

    static func choice(_ value: String, of name: String) -> String {
        let text: LocalizedStringResource? = switch (name, value) {
        case ("type", "remote"): "On the web"
        case ("type", "local"): "On the server"
        case ("type", "oidc"): "Company sign-in"
        case ("type", "command"): "With a command"
        case ("type", "summary"): "OpenCode’s summary"
        case ("type", "native"): "The provider’s own"
        case ("mode", "primary"): "Chats"
        case ("mode", "subagent"): "Tasks"
        case ("mode", "all"): "Chats and tasks"
        case ("effect", "allow"): "Always allow"
        case ("effect", "ask"): "Ask"
        case ("effect", "deny"): "Never"
        case ("share", "manual"): "When you ask"
        case ("share", "auto"): "Every chat"
        case ("share", "disabled"), ("update", "disable"): "Off"
        case ("update", "auto"), ("interval", "auto"), ("protocol", "auto"): "Automatic"
        case ("update", "notify"): "Tell me"
        case ("provider", "random"): "Any of them"
        case ("protocol", "legacy"): "Older"
        case ("token", "access"): "Access token"
        case ("token", "id"): "ID token"
        case ("encoding", "none"), ("auth", "none"): "None"
        default: nil
        }
        // An identifier such as a protocol date stays as it is.
        return text.map { String(localized: $0) } ?? (value.contains(where: \.isNumber) ? value : plain(value))
    }

    /// The unit behind a number.
    static func unit(_ name: String) -> String? {
        switch name {
        case "max_lines": String(localized: "lines")
        case "max_bytes", "max_base64_bytes": String(localized: "bytes")
        case "max_width", "max_height": String(localized: "pixels")
        case "tokens", "context", "size", "min", "max", "buffer": String(localized: "tokens")
        default: nil
        }
    }

    /// Numbers that OpenCode counts in thousandths of a second.
    static func isWait(_ name: String) -> Bool {
        ["startup", "catalog", "execution", "timeout", "headerTimeout", "chunkTimeout"].contains(name)
    }

    static let maxWaitMilliseconds: Decimal = 9_007_199_254_740_991

    static func acceptsWait(_ seconds: Decimal, schema: OCValue, in settingsSchema: OCSettingsSchema) -> Bool {
        guard seconds > 0, !seconds.isNaN, seconds <= maxWaitMilliseconds / 1_000 else { return false }
        let milliseconds = seconds * 1_000
        return !milliseconds.isNaN && settingsSchema.accepts(.number(milliseconds), at: schema)
    }

    static func wait(_ milliseconds: Decimal) -> String {
        guard !milliseconds.isNaN else { return String(localized: "Unavailable") }
        let seconds = NSDecimalNumber(decimal: milliseconds / 1_000).doubleValue
        // Duration.seconds traps for non-finite values or magnitudes beyond Int64.
        guard seconds.isFinite, abs(seconds) <= 9_007_199_254_741 else {
            return String(localized: "\((milliseconds / 1_000).formatted()) seconds")
        }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide,
                                                          fractionalPart: .show(length: seconds == seconds.rounded() ? 0 : 1)))
    }

    /// What one entry of a list is called.
    static func entry(_ name: String) -> String {
        let text: LocalizedStringResource = switch name {
        case "formatter", "lsp": "tool"
        case "servers": "connection"
        case "commands": "command"
        case "agents": "agent"
        case "providers": "provider"
        case "identities": "sign-in"
        case "references": "folder or repository"
        case "models": "model"
        case "permissions", "policies": "rule"
        case "plugins": "plugin"
        case "skills": "folder or address"
        case "instructions": "file or address"
        case "ignore": "folder or pattern"
        case "extensions": "file type"
        case "variants", "effort": "level"
        case "headers", "environment", "env": "value"
        case "machine_relays": "relay"
        default: "one"
        }
        return String(localized: text)
    }
}

/// A command as one line, split the way a shell splits it.
enum OCCommandLine {
    static func join(_ words: [String]) -> String {
        words.map { word in
            guard word.isEmpty || word.hasPrefix("—") || word.contains(where: { $0.isWhitespace || "\"'\\“”„‘’".contains($0) }) else { return word }
            return "\"" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }.joined(separator: " ")
    }

    /// Nil while a quotation mark is still open.
    static func split(_ text: String) -> [String]? {
        var words: [String] = [], word = "", started = false, escaped = false
        var quote: Character?
        for character in text {
            if escaped {
                // Inside quotes only these two need a backslash, so any other one was meant.
                if quote != nil, character != "\"", character != "\\" { word.append("\\") }
                word.append(character)
                escaped = false
            } else if character == "\\", quote.map({ !"'‘’".contains($0) }) ?? true {
                escaped = true
                started = true
            } else if let open = quote {
                // Smart quotes can delimit typed words. Straight quotes keep the word's punctuation.
                if character == open || "“”„".contains(open) && "“”„".contains(character)
                    || "‘’".contains(open) && "‘’".contains(character) {
                    quote = nil
                } else { word.append(character) }
            } else if "\"'“”„‘’".contains(character) {
                quote = character
                started = true
            } else if character.isWhitespace {
                if started { words.append(word) }
                word = ""
                started = false
            } else {
                // A phone's keyboard turns the two hyphens that start an option into a dash.
                word += character == "—" && !started ? "--" : String(character)
                started = true
            }
        }
        guard quote == nil, !escaped else { return nil }
        return started ? words + [word] : words
    }
}
