import Foundation

/// GitHub as the server sees it, through the server's own `gh`. The sign-in stays there:
/// nothing here asks for, reads or prints the token.
struct OCGitHub: Sendable {
    enum Account: Equatable, Sendable {
        case signedIn(String), signedOut, unavailable
    }
    struct Code: Equatable, Sendable {
        let value: String
        static let page = URL(string: "https://github.com/login/device")!
    }
    struct SignedOut: LocalizedError {
        var errorDescription: String? { "Sign in to GitHub to see your repositories." }
    }
    static let missingTool = String(localized: "GitHub’s command line tool, gh, isn’t installed on this server.")

    let command: OCServerCommand

    func account() async throws -> Account {
        let result = try await command.run("gh api user --hostname github.com --jq .login", timeout: .seconds(30))
        return try Self.account(result)
    }

    static func account(_ result: OCServerCommand.Result) throws -> Account {
        if result.succeeded {
            let name = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { throw unreachable }
            return .signedIn(name)
        }
        switch result.exit {
        case 127: return .unavailable
        // gh leaves with 4 when it has no sign-in, and GitHub answers 401 to one that was revoked.
        case 4: return .signedOut
        default:
            if result.output.contains("HTTP 401") { return .signedOut }
            throw unreachable
        }
    }

    /// Everything the account can open, the ones pushed to last first.
    func repositories() async throws -> [OCRepository] {
        let row = "[.owner.login,.name,.private,.default_branch]|@json"
        let result = try await command.run(
            "gh api --hostname github.com --paginate 'user/repos?per_page=100&sort=pushed' --jq '.[]|\(row)'")
        return try Self.repositories(result)
    }

    /// One repository by name. This is also the check that the account can open it.
    func repository(_ wanted: OCRepository) async throws -> OCRepository {
        let row = "[.owner.login,.name,.private,.default_branch]|@json"
        let result = try await command.run(
            "gh api --hostname github.com \(OCServerCommand.quote("repos/" + wanted.slug)) --jq '\(row)'", timeout: .seconds(30))
        if result.output.contains("HTTP 404") {
            throw OCError("GitHub can’t find \(wanted.slug), or this account can’t open it.")
        }
        guard let found = try Self.repositories(result).first else { throw Self.unreachable }
        return found
    }

    static func repositories(_ result: OCServerCommand.Result) throws -> [OCRepository] {
        guard result.succeeded else {
            switch try account(result) {
            case .signedIn: throw unreachable
            case .signedOut: throw SignedOut()
            case .unavailable: throw OCError(missingTool)
            }
        }
        return result.output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let row = try? JSONDecoder().decode(OCValue.self, from: Data(line.utf8)).array, row.count == 4,
                  let owner = row[0].string, let name = row[1].string else { return nil }
            return OCRepository(owner: owner, name: name, isPrivate: row[2].bool ?? false, branch: row[3].string)
        }
    }

    private static var unreachable: OCError { OCError("The server couldn’t reach GitHub. Try again in a moment.") }

    // MARK: - Signing in

    private static let signInKind: OCValue = "github-sign-in"
    static let codeLifetime = Duration.seconds(16 * 60)

    /// Start GitHub's own device sign-in, then let Git on the server use it.
    /// Without the workflow scope, GitHub refuses pushes that change its Actions files.
    func startSignIn() async throws -> OCServerCommand.Run {
        try await command.start("""
        printf '\\n' | BROWSER=true gh auth login --hostname github.com --git-protocol https --web --skip-ssh-key --scopes workflow \
        && gh auth setup-git --hostname github.com
        """, metadata: ["unbound": Self.signInKind], timeout: Self.codeLifetime)
    }

    /// A brief server or network failure while waiting for GitHub, not a definitive answer.
    static func isTemporary(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let error = error as? URLError { return error.code != .cancelled }
        guard let error = error as? OCError, let status = error.status else { return false }
        return status == 408 || status == 425 || status == 429 || (500...599).contains(status)
    }

    func stopSignIn(_ id: String, until deadline: ContinuousClock.Instant, retryDelay: Duration = .seconds(5)) async {
        let clock = ContinuousClock()
        while !Task.isCancelled, clock.now < deadline {
            do {
                try await command.stop(id)
                return
            } catch let error as OCError where error.status == 404 {
                return
            } catch {
                // The job can outlive the sheet and a temporary loss of the server connection.
                do { try await clock.sleep(until: min(deadline, clock.now + retryDelay)) }
                catch { return }
            }
        }
    }

    /// The one-time code, once gh has printed it beside GitHub's own address.
    static func code(in output: String) -> Code? {
        guard output.contains(Code.page.absoluteString),
              let match = output.firstMatch(of: /\b[A-Z0-9]{4}-[A-Z0-9]{4}\b/) else { return nil }
        return Code(value: String(match.output))
    }

    func signOut(_ account: String) async throws {
        let result = try await command.run(
            "gh auth logout --hostname github.com --user \(OCServerCommand.quote(account))", timeout: .seconds(30))
        guard result.succeeded else { throw OCError("The server couldn’t sign out of GitHub.") }
    }
}
