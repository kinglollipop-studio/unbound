import Foundation

/// A GitHub repository, and the way a project's own OpenCode configuration names it.
struct OCRepository: Hashable, Sendable, Identifiable {
    let owner: String
    let name: String
    var isPrivate = false
    /// Where new work starts. Nil means the branch GitHub calls the default.
    var branch: String?

    var slug: String { owner + "/" + name }
    /// GitHub treats names as equal whatever their case.
    var id: String { slug.lowercased() }
    var page: URL? { URL(string: "https://github.com/" + slug) }

    init?(owner: String, name: String, isPrivate: Bool = false, branch: String? = nil) {
        func usable(_ part: String, _ extra: String) -> Bool {
            !part.isEmpty && part.utf8.count <= 100 && !part.hasPrefix("-") && part != "." && part != ".." &&
                part.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || extra.unicodeScalars.contains($0)) }
        }
        guard usable(owner, "-_"), usable(name, "-_.") else { return nil }
        self.owner = owner
        self.name = name
        self.isPrivate = isPrivate
        self.branch = branch
    }

    /// Accepts owner/name, a link to any page of the repository, or a clone address.
    init?(link: String) {
        var text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "ssh://", "git@", "www."] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        let hosted = text.lowercased().hasPrefix("github.com/") || text.lowercased().hasPrefix("github.com:")
        if hosted { text = String(text.dropFirst("github.com/".count)) }
        text = String(text.prefix { $0 != "?" && $0 != "#" })
        let parts = text.split(separator: "/").map(String.init)
        guard hosted ? parts.count >= 2 : parts.count == 2 else { return nil }
        let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        self.init(owner: parts[0], name: name)
    }

    // MARK: - On the server

    static func root(home: String) -> String { (home as NSString).appendingPathComponent("Repositories/github.com") }

    /// One full copy for each repository, shared by every project that uses it.
    func folder(home: String) -> String { Self.root(home: home) + "/" + id }

    /// Copies beside the final folder first, so an interrupted copy never looks finished.
    /// A copy the server cut short leaves its temporary folder, which a later one clears.
    static func copyCommand(_ slug: String, to folder: String) -> String {
        let q = OCServerCommand.quote
        let parent = (folder as NSString).deletingLastPathComponent
        return """
        set -e
        to=\(q(folder))
        [ ! -e "$to/.git" ] || exit 0
        [ ! -e "$to" ] || { echo "$to is in the way" >&2; exit 1; }
        mkdir -p \(q(parent))
        find \(q(parent)) -maxdepth 1 -name '.copy.*' -mmin +1440 -exec rm -rf {} + 2>/dev/null || true
        part="$(mktemp -d \(q(parent + "/.copy.XXXXXX")))"
        trap 'rm -rf "$part"' EXIT
        trap 'exit 1' HUP INT TERM
        git clone --progress \(q("https://github.com/" + slug + ".git")) "$part/copy"
        [ -e "$to" ] || mv "$part/copy" "$to"
        """
    }

    static let copyKind: OCValue = "repository-copy"
    func copyMetadata(to folder: String) -> OCValue {
        ["unbound": Self.copyKind, "repository": .string(id), "path": .string(folder)]
    }

    // MARK: - In the project's configuration

    /// OpenCode shows this text to every agent in the project.
    func reference(folder: String) -> OCValue {
        let start = branch.map { "origin/" + $0 } ?? "origin/HEAD"
        let text = """
        \(Self.nameMark)\(slug). \(Self.startMark)\(start). This folder is a shared copy: read it, but never edit it, \
        commit in it or switch its branch. It can be out of date, so run git pull --ff-only there before you rely on it. \
        Code changes here belong to a worker. The worker moves its own session into this folder, calls worktree_create, \
        and moves into the new worktree. There it runs git fetch origin and makes a branch from \(start). When the work \
        is done, it pushes the branch and opens a pull request with gh. The coordinator never moves its own conversation; \
        it gives the worker this path. If the folder is missing, it is still being copied.
        """
        return ["path": .string(folder), "description": .string(text)]
    }
    private static let nameMark = "GitHub repository "
    private static let startMark = "New work starts from "

    /// The description names the repository, so a copy that was already on the server can stay where it is.
    init?(reference: OCValue) {
        guard reference["path"].string?.hasPrefix("/") == true, let text = reference["description"].string,
              text.hasPrefix(Self.nameMark) else { return nil }
        func phrase(after start: String.Index) -> Substring? {
            text[start...].range(of: ". ").map { text[start..<$0.lowerBound] }
        }
        guard let slug = phrase(after: text.index(text.startIndex, offsetBy: Self.nameMark.count)),
              var found = OCRepository(link: String(slug)) else { return nil }
        if let mark = text.range(of: Self.startMark), let start = phrase(after: mark.upperBound),
           start.hasPrefix("origin/"), start != "origin/HEAD" { found.branch = String(start.dropFirst(7)) }
        self = found
    }

    /// The short name agents see. Two owners can use the same repository name.
    func alias(avoiding taken: some Collection<String>) -> String {
        let used = Set(taken.map { $0.lowercased() })
        if !used.contains(name.lowercased()) { return name }
        let long = owner + "-" + name
        guard used.contains(long.lowercased()) else { return long }
        return (2...).lazy.map { "\(long)-\($0)" }.first { !used.contains($0.lowercased()) } ?? long
    }

    /// How far `git clone --progress` has come, from 0 to 1.
    static func progress(_ output: String) -> Double? {
        // Output arrives in pieces, so the last line can stop before its percentage does.
        func last(_ matches: [Regex<(Substring, Substring)>.Match]) -> Double? {
            matches.last.flatMap { Double($0.output.1) }.map { min($0, 100) / 100 }
        }
        if let resolving = last(output.matches(of: /Resolving deltas: +(\d+)%/)) { return 0.9 + resolving * 0.1 }
        return last(output.matches(of: /Receiving objects: +(\d+)%/)).map { $0 * 0.9 }
    }

    /// Git's words for a failed copy, in plain ones.
    static func failure(_ output: String) -> String {
        let text = output.lowercased()
        if text.contains(" is in the way") { return "A folder with this name is already on the server, and it isn’t a Git copy." }
        if text.contains("git: not found") || text.contains("git: command not found") {
            return "Git isn’t installed on this server."
        }
        if text.contains("could not read username") || text.contains("authentication failed") {
            return "Sign in to GitHub to copy this repository."
        }
        if text.contains("not found") { return "GitHub can’t find this repository, or this account can’t open it." }
        if text.contains("no space left") { return "The server is out of space." }
        if text.contains("could not resolve host") || text.contains("failed to connect") || text.contains("timed out") {
            return "The server couldn’t reach GitHub."
        }
        return "The copy didn’t finish."
    }
}
