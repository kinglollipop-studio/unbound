import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private func document(_ text: String) throws -> OCJSONDocument { try OCJSONDocument(Data(text.utf8)) }

@Test func permissionsListOnlyTheRulesThatStillCount() throws {
    let rows = try document("""
    { "permissions": [
      { "action": "shell", "resource": "rm *", "effect": "ask" },
      { "action": "edit", "resource": "*", "effect": "ask" },
      { "action": "edit", "resource": "*", "effect": "allow" },
      { "action": "read", "resource": "notes/*", "effect": "deny" }
    ] }
    """).value["permissions"].array
    let kept = OCPermissionRule.inForce(rows)
    #expect(kept.map { $0.offset } == [0, 2, 3])
    #expect(kept.map { $0.rule.effect } == [.ask, .allow, .deny])

    let silenced = rows + [["action": "*", "resource": "*", "effect": "allow"]]
    #expect(OCPermissionRule.inForce(silenced).map { $0.offset } == [4])
}

@Test func addingARuleForEverythingKeepsItsExceptions() throws {
    let source = try document("""
    {
      // Kept by the owner.
      "permissions": [{ "action": "shell", "resource": "rm *", "effect": "ask" }]
    }
    """)
    let broad = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "*", effect: .allow), to: source))
    #expect(broad.value["permissions"].array.map { $0["resource"] } == ["*", "rm *"])

    let narrow = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "git push *", effect: .ask), to: broad))
    #expect(narrow.value["permissions"].array.map { $0["resource"] } == ["*", "rm *", "git push *"])
    #expect(String(decoding: narrow.bytes, as: UTF8.self).contains("// Kept by the owner."))

    // The same rule again changes the one that is there.
    let changed = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "rm *", effect: .deny), to: narrow))
    #expect(changed.value["permissions"].array.map { $0["effect"] } == ["allow", "deny", "ask"])

    #expect(throws: (any Error).self) {
        try OCPermissionRule.adding(.init(action: "shell", resource: "{env:HOME}/*", effect: .allow), to: source)
    }
}

@Test func aRuleGoesAfterAWiderOneThatWouldSilenceIt() throws {
    let source = try document("""
    { "permissions": [
      { "action": "generate_video", "resource": "*", "effect": "ask" },
      { "action": "generate_video", "resource": "xai/lite", "effect": "allow" },
      { "action": "*", "resource": "*", "effect": "allow" },
      { "action": "generate_video", "resource": "xai/full", "effect": "deny" }
    ] }
    """)
    let changed = try OCJSONDocument(OCPermissionRule.adding(.init(action: "generate_video", resource: "*", effect: .deny), to: source))
    let kept = OCPermissionRule.inForce(changed.value["permissions"].array).map(\.rule)
    #expect(kept.map(\.resource) == ["*", "*", "xai/full"] && kept.map(\.effect) == [.allow, .deny, .deny])
}

@Test func changingAnArrayMemberKeepsItsPlaceAndTheRestOfTheFile() throws {
    let source = try document("""
    { "permissions": [ /* first */ {"action":"a"}, {"action":"b"}, {"action":"a"} ], "shell": "zsh" }
    """)
    let changed = try OCJSONDocument(source.changing(["action": "a"], to: ["action": "c"], at: ["permissions"]))
    #expect(changed.value["permissions"].array.map { $0["action"] } == ["a", "b", "c"])
    #expect(String(decoding: changed.bytes, as: UTF8.self).contains("/* first */"))
    let removed = try OCJSONDocument(source.changing(["action": "a"], to: nil, at: ["permissions"]))
    #expect(removed.value["permissions"].array.map { $0["action"] } == ["b"])
    #expect(removed.value["shell"] == "zsh")
}

@Test(arguments: [
    ("shell", "rm *", "Deleting files", "Commands that start with rm"),
    ("shell", "git push --force *", "Overwriting history on GitHub", "Commands that start with git push --force"),
    ("shell", "npm test *", "Running npm test", "Commands that start with npm test"),
    ("shell", "*", "Running commands", nil),
    ("read", "*.env", "Reading secret files", "Such as .env"),
    ("edit", "*", "Changing files", nil),
    ("webfetch", "https://example.com/*", "Opening some web pages", "https://example.com/*"),
    ("notion_search_pages", "*", "Using Notion", "search pages"),
    ("notion_*", "*", "Using Notion", nil)
] as [(String, String, String, String?)])
func permissionsReadInPlainWords(action: String, resource: String, title: String, detail: String?) {
    let words = OCPermissionWords(action: action, resource: resource)
    #expect(words.title == title)
    #expect(words.detail == detail)
}

@Test func serverSettingsShowWhatTheFileSays() throws {
    #expect(OCSettingIndex.value("share", "manual") == "When you ask")
    #expect(OCSettingIndex.value("shell", "/bin/zsh") == "zsh")
    #expect(OCSettingIndex.value("snapshots", nil) == "On")
    #expect(OCSettingIndex.value("formatter", nil) == "Off")
    #expect(OCSettingIndex.value("lsp", ["swift": ["disabled": true]]) == "My choice")
    let schema = try #require(OCSettingsSchema.bundled)
    #expect(schema.properties.keys.filter { OCSettingIndex.summary($0) == nil } == [])
}

@Test func wildcardActionRuleGoesBeforeCategoryRulesAndKeepsMarkers() throws {
    let skillRule: OCValue = ["action": "skill", "effect": "deny", "resource": "manual-skill"]
    let start = try document("""
    {
      // Kept by the owner.
      "permissions": [
        { "action": "edit", "resource": "*", "effect": "deny" }, // Keep edit comment
        {/* Unbound skill access */"action":"skill","effect":"deny","resource":"manual-skill"}
      ]
    }
    """)
    let updated = try OCJSONDocument(OCPermissionRule.adding(.init(action: "*", resource: "*", effect: .allow), to: start))
    let rows = updated.value["permissions"].array
    #expect(rows.map { $0["action"] } == ["*", "edit", "skill"])
    #expect(OCPermissionRule.inForce(rows).map(\.rule.action) == ["*", "edit", "skill"])
    let text = String(decoding: updated.bytes, as: UTF8.self)
    #expect(text.contains("// Kept by the owner."))
    #expect(text.contains("// Keep edit comment"))
    #expect(try updated.containsMarked(skillRule, at: ["permissions"], marker: "Unbound skill access"))

    // Adding a broad rule for another tool also preserves skill markers in the same array.
    let withShell = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "rm *", effect: .ask), to: updated))
    let withAllShell = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "*", effect: .allow), to: withShell))
    #expect(try withAllShell.containsMarked(skillRule, at: ["permissions"], marker: "Unbound skill access"))
    #expect(OCPermissionRule.inForce(withAllShell.value["permissions"].array).filter { $0.rule.action == "shell" }.map(\.rule.resource) == ["*", "rm *"])
}

@Test func wildcardRulesReplaceOnlyWhatTheyCover() throws {
    let rows = try document("""
    { "permissions": [
      { "action": "shell", "resource": "git push --force *", "effect": "deny" },
      { "action": "shell", "resource": "git *", "effect": "allow" },
      { "action": "notion_search", "resource": "*", "effect": "deny" },
      { "action": "notion_*", "resource": "*", "effect": "allow" },
      { "action": "read", "resource": "*.env", "effect": "deny" },
      { "action": "read", "resource": "*", "effect": "ask" },
      { "action": "shell", "resource": "git log *", "effect": "deny" }
    ] }
    """).value["permissions"].array
    let kept = OCPermissionRule.inForce(rows)
    #expect(kept.map(\.offset) == [1, 3, 5, 6])
    #expect(kept.map(\.rule.effect) == [.allow, .allow, .ask, .deny])
}

@Test func addingBroaderWildcardRulesKeepsEarlierNeverAllowsWinning() throws {
    let source = try document("""
    {
      // Kept by the owner.
      "permissions": [
        { "action": "shell", "resource": "rm *", "effect": "deny" },
        { "action": "shell", "resource": "git push --force *", "effect": "deny" },
        { "action": "shell", "resource": "git log *", "effect": "ask" },
        { "action": "notion_search", "resource": "*", "effect": "deny" }
      ]
    }
    """)
    let added = try OCJSONDocument(OCPermissionRule.adding(.init(action: "shell", resource: "git *", effect: .allow), to: source))
    let rows = added.value["permissions"].array
    #expect(rows.map { $0["resource"] } == ["rm *", "git *", "git push --force *", "git log *", "*"])
    #expect(rows.map { $0["effect"] } == ["deny", "allow", "deny", "ask", "deny"])
    #expect(String(decoding: added.bytes, as: UTF8.self).contains("// Kept by the owner."))

    let wider = try OCJSONDocument(OCPermissionRule.adding(.init(action: "notion_*", resource: "*", effect: .allow),
                                                           to: added))
    #expect(wider.value["permissions"].array.compactMap { $0["action"].string } ==
            ["shell", "shell", "shell", "shell", "notion_*", "notion_search"])
    #expect(wider.value["permissions"].array.map { $0["effect"] } == ["deny", "allow", "deny", "ask", "allow", "deny"])
}

@Test func wildcardGrantKeepsAWildcardDenialOnItsOwnAction() throws {
    func rule(_ action: String, _ resource: String, _ effect: String) -> OCValue {
        ["action": .string(action), "resource": .string(resource), "effect": .string(effect)]
    }
    let file = OCFile(directory: "/work", name: "opencode.jsonc", original: nil)
    let configured: OCValue = ["info": ["permissions": .array([
        rule("*", "rm build/*", "deny")
    ])]]
    let grant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["rm *"])
    #expect(try grant.additions(to: file, entries: [configured])
        == [rule("shell", "rm *", "allow"), rule("*", "rm build/*", "deny")])
}

@Test func aWideProjectRuleKeepsWhatIsNeverAllowed() throws {
    let shared = try document(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"},{"action":"read","resource":"*.env","effect":"deny"},{"action":"shell","resource":"sudo *","effect":"ask"}]}"#)
    func add(_ rule: OCPermissionRule, to text: String = "{}") throws -> [String] {
        let start = try document(text)
        let bytes = try OCPermissionRule.keepingDenials(of: shared, after: rule, in: OCPermissionRule.adding(rule, to: start))
        return try OCJSONDocument(bytes).value["permissions"].array.map {
            [$0["action"], $0["resource"], $0["effect"]].compactMap(\.string).joined(separator: " ")
        }
    }
    #expect(try add(.init(action: "shell", resource: "*", effect: .allow)) == ["shell * allow", "shell rm * deny"])
    #expect(try add(.init(action: "*", resource: "*", effect: .ask)) == ["* * ask", "shell rm * deny", "read *.env deny"])
    // The same or a narrower rule is the project's own exception.
    #expect(try add(.init(action: "shell", resource: "rm *", effect: .allow)) == ["shell rm * allow"])
    #expect(try add(.init(action: "shell", resource: "rm build/*", effect: .allow)) == ["shell rm build/* allow"])
    #expect(try add(.init(action: "shell", resource: "ls *", effect: .allow)) == ["shell ls * allow"])
    // An answer that the project already has stays.
    #expect(try add(.init(action: "shell", resource: "*", effect: .allow),
                    to: #"{"permissions":[{"action":"shell","resource":"rm *","effect":"ask"}]}"#) == ["shell * allow", "shell rm * ask"])
}

@Test func aProjectRuleThatWasAlreadyThereIsFoundAndBlocked() throws {
    let denied = OCPermissionRule(action: "shell", resource: "rm *", effect: .deny)
    func blocked(_ text: String) throws -> [String]? {
        let start = try document(text)
        guard OCPermissionRule.undoing(denied, in: start.value["permissions"].array) != nil else {
            #expect(try OCPermissionRule.blocking(denied, in: start) == start.bytes)
            return nil
        }
        let rows = try OCJSONDocument(OCPermissionRule.blocking(denied, in: start)).value["permissions"].array
        #expect(OCPermissionRule.undoing(denied, in: rows) == nil)
        return rows.map { [$0["action"], $0["resource"], $0["effect"]].compactMap(\.string).joined(separator: " ") }
    }
    let wide = #"{"action":"shell","resource":"*","effect":"allow"}"#
    #expect(try blocked(#"{"permissions":[\#(wide)]}"#) == ["shell * allow", "shell rm * deny"])
    #expect(try blocked(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"allow"}]}"#) == ["shell rm * deny"])
    #expect(try blocked(#"{"permissions":[{"action":"*","resource":"*","effect":"ask"}]}"#) == ["* * ask", "shell rm * deny"])
    // A denial from before the wide rule no longer counts, and an exception after it stays.
    #expect(try blocked(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"},\#(wide),{"action":"shell","resource":"rm build/*","effect":"allow"}]}"#)
        == ["shell rm * deny", "shell * allow", "shell rm * deny", "shell rm build/* allow"])
    // Blocked already, a narrower exception, or about something else.
    #expect(try blocked(#"{"permissions":[\#(wide),{"action":"shell","resource":"rm *","effect":"deny"}]}"#) == nil)
    #expect(try blocked(#"{"permissions":[{"action":"shell","resource":"rm build/*","effect":"allow"}]}"#) == nil)
    #expect(try blocked(#"{"permissions":[{"action":"edit","resource":"*","effect":"allow"}]}"#) == nil)
    #expect(try blocked("{}") == nil)
}

@Test func secretFileRulesPairAndEditTogether() throws {
    let source = """
    {
      // Keep this comment
      "permissions": [
        { "action": "read", "resource": "*.env", "effect": "allow" },
        { "action": "shell", "resource": "rm *", "effect": "ask" },
        { "action": "read", "resource": "*.env.*", "effect": "allow" }
      ]
    }
    """
    let file = OCFile(directory: "/home/.config/opencode", name: "opencode.jsonc", original: Data(source.utf8))
    let entries = try OCPermissionBook.rules(in: file, directory: nil, place: nil)
    #expect(entries.count == 2)
    #expect(entries[0].effect == .allow)
    #expect(entries[0].words == OCPermissionWords(action: "read", resource: "*.env"))
    guard case let .rules(paired, directory) = entries[0].source else {
        Issue.record("Expected paired rules entry")
        return
    }
    #expect(directory == nil && paired.map(\.resource) == ["*.env", "*.env.*"])

    let deniedBytes = try OCPermissionBook.editRules(paired, to: .deny, in: file.document)
    let deniedDoc = try OCJSONDocument(deniedBytes)
    #expect(String(decoding: deniedBytes, as: UTF8.self).contains("// Keep this comment"))
    #expect(deniedDoc.value["permissions"].array.map { $0["effect"] } == ["deny", "ask", "deny"])
    let deniedEntries = try OCPermissionBook.rules(in: OCFile(directory: file.directory, name: file.name, original: deniedBytes), directory: nil, place: nil)
    #expect(deniedEntries.count == 2 && deniedEntries[0].effect == .deny)
    guard case let .rules(deniedPair, _) = deniedEntries[0].source else {
        Issue.record("Expected paired denied entry")
        return
    }

    let removedBytes = try OCPermissionBook.editRules(deniedPair, to: nil, in: deniedDoc)
    let removedDoc = try OCJSONDocument(removedBytes)
    #expect(String(decoding: removedBytes, as: UTF8.self).contains("// Keep this comment"))
    #expect(removedDoc.value["permissions"].array.map { $0["action"] } == ["shell"])

    let onlyEnv = OCFile(directory: "/a", name: "opencode.jsonc", original: Data(#"{"permissions":[{"action":"read","resource":"*.env","effect":"allow"}]}"#.utf8))
    let onlyEnvDot = OCFile(directory: "/a", name: "opencode.jsonc", original: Data(#"{"permissions":[{"action":"read","resource":"*.env.*","effect":"allow"}]}"#.utf8))
    let allRead = OCFile(directory: "/a", name: "opencode.jsonc", original: Data(#"{"permissions":[{"action":"read","resource":"*","effect":"allow"}]}"#.utf8))
    let allEnv = OCFile(directory: "/a", name: "opencode.jsonc", original: Data(#"{"permissions":[{"action":"read","resource":"*.env*","effect":"deny"}]}"#.utf8))
    #expect(try OCPermissionBook.standardPatterns([onlyEnv]) == ["*.env.*"])
    #expect(try OCPermissionBook.standardPatterns([onlyEnvDot]) == ["*.env"])
    #expect(try OCPermissionBook.standardPatterns([onlyEnv, onlyEnvDot]).isEmpty)
    #expect(try OCPermissionBook.standardPatterns([file]).isEmpty)
    #expect(try OCPermissionBook.standardPatterns([allRead]).isEmpty)
    #expect(try OCPermissionBook.standardPatterns([allEnv]).isEmpty)

    // Mismatched effects stay separate rows.
    let split = OCFile(directory: "/a", name: "opencode.jsonc", original: Data("""
    {"permissions":[
      {"action":"read","resource":"*.env","effect":"allow"},
      {"action":"read","resource":"*.env.*","effect":"deny"}
    ]}
    """.utf8))
    #expect(try OCPermissionBook.rules(in: split, directory: nil, place: nil).map(\.effect) == [.allow, .deny])
}

@Test func globalTargetsCoverEveryProjectAndSeparateIDs() throws {
    let globalDir = "/home/.config/opencode"
    let sessionA = try OCSession(raw: ["id": "ses_a", "title": "Alpha", "projectID": "proj_a", "location": ["directory": "/work/a"]])
    let sessionC = try OCSession(raw: ["id": "ses_c", "title": "Other", "location": ["directory": "/work/c"]])
    let sharedSession = try OCSession(raw: ["id": "ses_s", "title": "Shared", "location": ["directory": .string(globalDir)]])
    let places = [
        OCPermissionBook.Place(projectID: "proj_a", title: "Alpha", folders: ["/work/a", globalDir]),
        OCPermissionBook.Place(projectID: "proj_b", title: "Beta", folders: ["/work/b"])
    ]
    let globalTargets = OCPermissionBook.projectTargets(project: nil, places: places, current: sessionC, globalDirectory: globalDir)
    #expect(globalTargets == [
        .init(folder: "/work/a", place: "Alpha", projectID: "proj_a"),
        .init(folder: "/work/b", place: "Beta", projectID: "proj_b"),
        .init(folder: "/work/c", place: "Other", projectID: nil)
    ])
    #expect(OCPermissionBook.projectTargets(project: sessionA, places: places, current: sessionA, globalDirectory: globalDir) == [
        .init(folder: "/work/a", place: nil, projectID: "proj_a")
    ])
    #expect(OCPermissionBook.projectTargets(project: sharedSession, places: places, current: sharedSession, globalDirectory: globalDir).isEmpty)

    let ruleBytes = Data(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"}]}"#.utf8)
    let first = try OCPermissionBook.rules(in: OCFile(directory: "/work/a", name: "opencode.jsonc", original: ruleBytes), directory: "/work/a", place: "Alpha")
    let second = try OCPermissionBook.rules(in: OCFile(directory: "/work/b", name: "opencode.jsonc", original: ruleBytes), directory: "/work/b", place: "Beta")
    #expect(first.map(\.id) != second.map(\.id))
}

@Test func ruleDraftKeepsWordsForEachSubject() {
    var draft = OCPermissionRuleDraft()
    #expect(!draft.changed)
    draft[.read] = "notes/*.md"
    #expect(draft[.change].isEmpty && draft.changed)
    draft[.change] = "src/*"
    draft[.other] = "notion_*"

    #expect(draft[.read] == "notes/*.md")
    draft[.read] = ""
    #expect(draft[.change] == "src/*")
    draft[.change] = ""
    #expect(draft.changed)
    #expect(draft[.other] == "notion_*")
    draft[.other] = ""
    #expect(!draft.changed)
}

private final class PermissionBookWire: URLProtocol {
    struct State: Sendable {
        var files: [String: Data] = [:]
        var saved: [String: [OCValue]] = [:]
        var holdRead: String?
        var session: OCSession?
        var revoked: [String] = []
        var failRevokeConfirmation = false
        var promptIDs: [String] = []
        var failPromptReply = false
        var gone: Set<String> = []
    }

    struct Held: @unchecked Sendable {
        let source: PermissionBookWire
        let url: URL
        let status: Int
        let bytes: Data
        func release() { source.respond(url, status: status, body: bytes) }
    }

    private let cancelled = Mutex(false)
    static let state = Mutex(State())
    static let gate = Mutex<Held?>(nil)

    static func release() {
        let held = gate.withLock { current in
            let held = current
            current = nil
            return held
        }
        held?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { cancelled.withLock { $0 = true } }

    override func startLoading() {
        guard let url = request.url, url.host == "perms-fixture.invalid", let method = request.httpMethod,
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let scope = query.first { $0.name == "location[directory]" }?.value ?? ""
        let rawBody = readBody()
        let result = Self.state.withLock { state -> (Int, Data, Bool) in
            if state.gone.contains(scope) { return (404, Self.json(["_tag": "LocationNotFoundError"]), false) }
            switch (method, url.path) {
            case ("GET", "/api/config"):
                if scope.isEmpty {
                    return (200, Self.json([
                        ["type": "directory", "path": "/home/.config/opencode"],
                        ["type": "document", "path": "/home/.config/opencode/opencode.jsonc"]
                    ]), false)
                }
                return (200, Self.json([
                    ["type": "document", "path": .string(scope + "/opencode.jsonc")]
                ]), false)
            case ("GET", "/api/fs/read/opencode.jsonc"):
                let hold = state.holdRead == scope
                if hold { state.holdRead = nil }
                if let bytes = state.files[scope] { return (200, bytes, hold) }
                return (404, Data(), hold)
            case ("POST", "/api/experimental/fs/write"):
                guard let rawBody else { return (400, Data(), false) }
                state.files[scope] = rawBody
                return (204, Data(), false)
            case ("GET", "/api/permission/saved"):
                if state.failRevokeConfirmation, !state.revoked.isEmpty {
                    state.failRevokeConfirmation = false
                    return (503, Data(), false)
                }
                let projectID = query.first { $0.name == "projectID" }?.value ?? ""
                return (200, Self.json(["data": .array(state.saved[projectID] ?? [])]), false)
            case ("DELETE", _) where url.path.hasPrefix("/api/permission/saved/"):
                let id = url.lastPathComponent
                state.revoked.append(id)
                for key in Array(state.saved.keys) {
                    state.saved[key]?.removeAll { $0["id"].string == id }
                }
                return (204, Data(), false)
            case ("GET", "/api/session/ses_a"):
                guard let session = state.session else { return (404, Data(), false) }
                return (200, Self.json(["data": session.raw]), false)
            case ("POST", let path) where path.hasPrefix("/api/session/ses_a/permission/") && path.hasSuffix("/reply"):
                return (204, Data(), false)
            case ("POST", "/api/session/ses_a/prompt"):
                guard let rawBody, let prompt = try? JSONDecoder().decode(OCValue.self, from: rawBody),
                      let id = prompt["id"].string else { return (400, Data(), false) }
                state.promptIDs.append(id)
                if state.failPromptReply {
                    state.failPromptReply = false
                    return (503, Data(), false)
                }
                return (200, Self.json(["data": ["id": .string(id), "sessionID": "ses_a", "type": "user",
                                                  "payload": ["text": prompt["text"]]]]), false)
            default:
                return (404, Data(), false)
            }
        }
        if result.2 {
            Self.gate.withLock { $0 = Held(source: self, url: url, status: result.0, bytes: result.1) }
        } else {
            respond(url, status: result.0, body: result.1)
        }
    }

    private func readBody() -> Data? {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func json(_ value: OCValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func respond(_ url: URL, status: Int, body: Data) {
        guard !cancelled.withLock({ $0 }) else { return }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) @MainActor
struct OCPermissionBookTests {
    private func makeWorkspace() throws -> (OCWorkspace, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PermissionBookWire.self]
        let session = URLSession(configuration: config)
        let api = try OCAPI(baseURL: #require(URL(string: "https://perms-fixture.invalid")), token: "fixture-token", transport: session)
        let workspace = OCWorkspace(api: api, profile: "perms-" + UUID().uuidString)
        workspace.home = "/home"
        return (workspace, session)
    }

    @Test func blockThereTooOnlyWritesTheNamedProject() async throws {
        let first = "/work/one/recap"
        let second = "/work/two/recap"
        let shared = Data(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"}]}"#.utf8)
        let own = Data(#"{"permissions":[{"action":"shell","resource":"*","effect":"allow"}]}"#.utf8)
        let globalDir = "/home/.config/opencode"
        PermissionBookWire.state.withLock { $0 = .init(files: [globalDir: shared, first: own, second: own]) }
        let (workspace, session) = try makeWorkspace()
        defer { session.retire() }
        workspace.sessions = try [("a", first), ("b", second)].map { id, folder in
            try OCSession(raw: ["id": .string("ses_" + id), "title": "Recap", "projectID": .string("proj_" + id),
                                "location": ["directory": .string(folder)]])
        }

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let denied = try #require(book.entries?.first { $0.effect == .deny })
        #expect(Set(denied.undone.map(\.text)) == ["Not blocked in Recap (\(first)), which allows all commands.",
                                                   "Not blocked in Recap (\(second)), which allows all commands."])
        let notice = try #require(denied.undone.first { $0.place == "Recap (\(first))" })
        await book.block(denied, in: notice, workspace: workspace)
        #expect(book.issue == nil)
        let after = PermissionBookWire.state.withLock { $0.files }
        let updated = try #require(after[first])
        #expect(try OCJSONDocument(updated).value["permissions"].array.map { $0["effect"] } == ["allow", "deny"])
        #expect(after[second] == own && after[globalDir] == shared)
    }

    @Test func undoResumesAfterASavedPermissionConfirmationFails() async throws {
        let chat = try OCSession(raw: ["id": "ses_a", "projectID": "proj_a", "location": ["directory": "/work/a"]])
        func saved(_ id: String, resource: String) -> OCValue {
            ["id": .string(id), "projectID": "proj_a", "action": "read", "resource": .string(resource),
             "time": ["created": 1, "updated": 1]]
        }
        let first = saved("psv_first", resource: "notes/*")
        let second = saved("psv_second", resource: "docs/*")
        PermissionBookWire.state.withLock {
            $0 = .init(saved: ["proj_a": [first, second]], session: chat, failRevokeConfirmation: true)
        }
        let (workspace, session) = try makeWorkspace()
        defer { session.retire() }
        let rows = try [first, second].map(OCSavedPermission.init)
        let receipt = OCPermissionReceipt(place: chat.id, after: nil, subject: "Reading files", outcome: .saved(session: chat, rows))
        workspace.permissionReceipts = [receipt]

        await workspace.undo(receipt)
        #expect(workspace.permissionReceipts.first?.outcome == receipt.outcome)
        #expect(PermissionBookWire.state.withLock { $0.revoked } == ["psv_first"])

        let changed = saved("psv_second", resource: "*")
        PermissionBookWire.state.withLock { $0.saved["proj_a"] = [changed] }
        await workspace.undo(try #require(workspace.permissionReceipts.first))
        #expect(workspace.permissionReceipts.first?.outcome == .saved(session: chat, [rows[1]]))
        #expect(PermissionBookWire.state.withLock { $0.saved["proj_a"] } == [changed])

        PermissionBookWire.state.withLock { $0.saved["proj_a"] = [second] }
        await workspace.undo(try #require(workspace.permissionReceipts.first))
        #expect(workspace.permissionReceipts.first?.outcome == .undone)
        #expect(PermissionBookWire.state.withLock { $0.revoked } == ["psv_first", "psv_second"])
        #expect(PermissionBookWire.state.withLock { $0.saved["proj_a"]?.isEmpty } == true)
    }

    @Test func concurrentUndoTapsOnlyRevokeWhatOnce() async throws {
        let chat = try OCSession(raw: ["id": "ses_a", "projectID": "proj_a", "location": ["directory": "/work/a"]])
        func saved(_ id: String, resource: String) -> OCValue {
            ["id": .string(id), "projectID": "proj_a", "action": "read", "resource": .string(resource),
             "time": ["created": 1, "updated": 1]]
        }
        let first = saved("psv_first", resource: "notes/*")
        let second = saved("psv_second", resource: "docs/*")
        PermissionBookWire.state.withLock { $0 = .init(saved: ["proj_a": [first, second]], session: chat) }
        let (workspace, session) = try makeWorkspace()
        defer { session.retire() }
        let rows = try [first, second].map(OCSavedPermission.init)
        let receipt = OCPermissionReceipt(place: chat.id, after: nil, subject: "Reading files", outcome: .saved(session: chat, rows))
        workspace.permissionReceipts = [receipt]

        async let one: Void = workspace.undo(receipt)
        async let two: Void = workspace.undo(receipt)
        _ = await (one, two)
        #expect(PermissionBookWire.state.withLock { $0.revoked } == ["psv_first", "psv_second"])
        #expect(workspace.permissionReceipts.first?.outcome == .undone)
        #expect(workspace.undoingReceipts.isEmpty)
    }

    @Test func duplicateCardsShareOneAnswerState() throws {
        let (workspace, session) = try makeWorkspace()
        defer { session.retire() }
        let first = workspace.permissionSlot(sessionID: "ses_a", requestID: "per_1")
        #expect(workspace.permissionSlot(sessionID: "ses_a", requestID: "per_1") === first)
        #expect(workspace.permissionSlot(sessionID: "ses_a", requestID: "per_2") !== first)
        first.answered = true
        #expect(workspace.permissionSlot(sessionID: "ses_a", requestID: "per_1").answered)
    }

    @Test func retryingADenialReusesItsNativeMessageID() async throws {
        PermissionBookWire.state.withLock { $0 = .init(failPromptReply: true) }
        let (workspace, session) = try makeWorkspace()
        defer { session.retire() }
        let chat = try OCSession(raw: ["id": "ses_a", "location": ["directory": "/work/a"]])
        workspace.sessions = [chat]
        try await workspace.answer(.init(sessionID: chat.id, requestID: "per_first", decision: .reject, action: "read", place: chat.id))
        await workspace.permissionGrantTask?.value
        let denied = try #require(workspace.permissionReceipts.last)

        await workspace.undo(denied)
        #expect(workspace.permissionReceipts.last == denied)
        await workspace.undo(try #require(workspace.permissionReceipts.last))
        #expect(workspace.permissionReceipts.last?.outcome == .askedAgain)

        try await workspace.answer(.init(sessionID: chat.id, requestID: "per_second", decision: .reject, action: "read", place: chat.id))
        await workspace.permissionGrantTask?.value
        await workspace.undo(try #require(workspace.permissionReceipts.last))
        let ids = PermissionBookWire.state.withLock { $0.promptIDs }
        try #require(ids.count == 3)
        #expect(ids[0] == ids[1])
        #expect(ids[1] != ids[2])
    }

    /// An old chat can name a folder that was deleted since. Nothing about it is left to read.
    @Test func aFolderThatIsGoneIsLeftOut() async throws {
        let empty = Data(#"{"permissions":[]}"#.utf8)
        PermissionBookWire.state.withLock {
            $0 = .init(files: ["/home/.config/opencode": empty, "/work/a": empty],
                       saved: ["proj_a": [["id": "psv_a", "projectID": "proj_a", "action": "shell", "resource": "npm test *",
                                           "time": ["created": 1, "updated": 1]]]],
                       gone: ["/var/tmp/old", "/work/older"])
        }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }
        let alpha = try OCSession(raw: ["id": "ses_a", "title": "Alpha", "projectID": "proj_a", "location": ["directory": "/work/a"]])
        let older = try OCSession(raw: ["id": "ses_d", "title": "Older", "projectID": "proj_a", "location": ["directory": "/work/older"]])
        let old = try OCSession(raw: ["id": "ses_o", "title": "Old", "projectID": "proj_o", "location": ["directory": "/var/tmp/old"]])
        workspace.sessions = [older, old, alpha]
        workspace.thread = OCThread(client: workspace.client, session: alpha, profile: workspace.profile)

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        #expect(book.issue == nil)
        #expect(book.unread == nil)

        // A choice for the project still changes where its folder is there.
        let saved = try #require(book.entries?.first { $0.id == "psv_a" })
        await book.choose(.deny, for: saved, in: workspace, project: nil)
        #expect(book.issue == nil)
        #expect(book.entries?.contains { $0.id == "psv_a" } == false)
        #expect(book.entries?.contains { $0.effect == .deny } == true)
    }

    @Test func globalPermissionsShowsConvertedOtherProjectRulesAndKeepsGlobalSecretDefault() async throws {
        let globalDir = "/home/.config/opencode"
        PermissionBookWire.state.withLock {
            $0 = .init(
                files: [
                    globalDir: Data(#"{"permissions":[]}"#.utf8),
                    "/work/a": Data(#"{"permissions":[{"action":"read","resource":"*.env","effect":"allow"},{"action":"read","resource":"*.env.*","effect":"allow"}]}"#.utf8),
                    "/work/b": Data(#"{"permissions":[]}"#.utf8)
                ],
                saved: [
                    "proj_b": [[
                        "id": "psv_beta1", "projectID": "proj_b", "action": "shell", "resource": "npm test *",
                        "time": ["created": 1, "updated": 1]
                    ]]
                ]
            )
        }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }
        let alpha = try OCSession(raw: ["id": "ses_a", "title": "Alpha", "projectID": "proj_a", "location": ["directory": "/work/a"]])
        let beta = try OCSession(raw: ["id": "ses_b", "title": "Beta", "projectID": "proj_b", "location": ["directory": "/work/b"]])
        workspace.sessions = [alpha, beta]
        workspace.thread = OCThread(client: workspace.client, session: alpha, profile: workspace.profile)

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let loaded = try #require(book.entries)
        #expect(book.issue == nil)
        // Project A's .env override must not hide the global default, and must pair into one row.
        #expect(loaded.contains { $0.id == "standard.env" })
        #expect(loaded.filter { $0.place == "Alpha" }.count == 1)

        // Converting Project B's saved permission keeps the new rule visible in global Permissions.
        let savedBeta = try #require(loaded.first { $0.id == "psv_beta1" })
        await book.choose(.deny, for: savedBeta, in: workspace, project: nil)
        #expect(book.issue == nil)
        let afterConvert = try #require(book.entries)
        #expect(!afterConvert.contains { $0.id == "psv_beta1" })
        let converted = try #require(afterConvert.first { $0.place == "Beta" && $0.effect == .deny })
        await book.remove(converted, in: workspace, project: nil)
        #expect(book.issue == nil)
        #expect(book.entries?.contains { $0.place == "Beta" } == false)

        // Changing and removing the global secret-files row keeps it as a single paired entry and leaves no stray rule.
        let standard = try #require(book.entries?.first { $0.id == "standard.env" })
        await book.choose(.allow, for: standard, in: workspace, project: nil)
        #expect(book.issue == nil)
        let globalEnvRows = try #require(book.entries).filter { $0.place == nil && $0.words.title == String(localized: "Reading secret files") }
        #expect(globalEnvRows.count == 1 && globalEnvRows[0].effect == .allow)
        await book.remove(globalEnvRows[0], in: workspace, project: nil)
        #expect(book.issue == nil)
        #expect(book.entries?.contains { $0.id == "standard.env" } == true)
        let globalBytes = try #require(PermissionBookWire.state.withLock { $0.files[globalDir] })
        #expect(try OCJSONDocument(globalBytes).value["permissions"].array.isEmpty)
    }

    @Test func globalPageShowsAndBlocksWhatAProjectAlreadyUndid() async throws {
        let globalDir = "/home/.config/opencode"
        let files = [
            globalDir: Data(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"}]}"#.utf8),
            "/work/a": Data("""
            {
              // Kept by the owner.
              "permissions": [{ "action": "shell", "resource": "*", "effect": "allow" }]
            }
            """.utf8),
            "/work/b": Data(#"{"permissions":[]}"#.utf8)
        ]
        PermissionBookWire.state.withLock { $0 = .init(files: files) }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }
        workspace.sessions = try [("a", "Recap"), ("b", "Beta")].map { id, title in
            try OCSession(raw: ["id": .string("ses_" + id), "title": .string(title), "projectID": .string("proj_" + id),
                                "location": ["directory": .string("/work/" + id)]])
        }

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let denied = try #require(book.entries?.first { $0.effect == .deny })
        #expect(denied.undone.map(\.text) == ["Not blocked in Recap, which allows all commands."])
        // Opening the page changes nothing.
        #expect(PermissionBookWire.state.withLock { $0.files } == files)

        await book.block(denied, in: try #require(denied.undone.first), workspace: workspace)
        #expect(book.issue == nil)
        #expect(book.entries?.allSatisfy { $0.undone.isEmpty } == true)
        let after = PermissionBookWire.state.withLock { $0.files }
        #expect(after[globalDir] == files[globalDir] && after["/work/b"] == files["/work/b"])
        let own = try #require(after["/work/a"])
        #expect(String(decoding: own, as: UTF8.self).contains("// Kept by the owner."))
        #expect(try OCJSONDocument(own).value["permissions"].array.map { $0["effect"] } == ["allow", "deny"])
    }

    @Test func changingASavedProjectPermissionToAskKeepsSharedDenials() async throws {
        let globalDir = "/home/.config/opencode"
        let files = [
            globalDir: Data(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"deny"}]}"#.utf8),
            "/work/a": Data(#"{"permissions":[]}"#.utf8)
        ]
        let saved: OCValue = ["id": "psv_a", "projectID": "proj_a", "action": "shell", "resource": "*",
                              "time": ["created": 1, "updated": 1]]
        PermissionBookWire.state.withLock { $0 = .init(files: files, saved: ["proj_a": [saved]]) }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }
        let chat = try OCSession(raw: ["id": "ses_a", "title": "Alpha", "projectID": "proj_a",
                                       "location": ["directory": "/work/a"]])
        workspace.sessions = [chat]

        let book = OCPermissionBook()
        await book.load(workspace, project: chat)
        let entry = try #require(book.entries?.first { $0.id == "psv_a" })
        await book.choose(.ask, for: entry, in: workspace, project: chat)
        #expect(book.issue == nil)
        let own = try #require(PermissionBookWire.state.withLock { $0.files["/work/a"] })
        #expect(try OCJSONDocument(own).value["permissions"].array.map {
            [$0["action"], $0["resource"], $0["effect"]].compactMap(\.string).joined(separator: " ")
        } == ["shell * ask", "shell rm * deny"])
        #expect(PermissionBookWire.state.withLock { $0.revoked } == ["psv_a"])
    }

    @Test func changingTheSecretFileDefaultKeepsAnExplicitDenial() async throws {
        let globalDir = "/home/.config/opencode"
        let denial: OCValue = ["action": "read", "resource": "*.env", "effect": "deny"]
        let settings: OCValue = ["permissions": [denial]]
        let bytes = try JSONEncoder().encode(settings)
        PermissionBookWire.state.withLock { $0 = .init(files: [globalDir: bytes]) }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let standard = try #require(book.entries?.first { $0.id == "standard.env" })
        await book.choose(.allow, for: standard, in: workspace, project: nil)

        #expect(book.issue == nil)
        let saved = try #require(PermissionBookWire.state.withLock { $0.files[globalDir] })
        #expect(try OCJSONDocument(saved).value["permissions"].array == [
            denial, ["action": "read", "resource": "*.env.*", "effect": "allow"]
        ])
    }

    @Test func adoptingASavedGlobalFilePreventsConflictOnNextEdit() async throws {
        let globalDir = "/home/.config/opencode"
        PermissionBookWire.state.withLock {
            $0 = .init(files: [globalDir: Data(#"{"share":"manual","permissions":[]}"#.utf8)])
        }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let updatedBytes = Data(#"{"share":"auto","permissions":[]}"#.utf8)
        PermissionBookWire.state.withLock { $0.files[globalDir] = updatedBytes }
        book.adopt(OCFile(directory: globalDir, name: "opencode.jsonc", original: updatedBytes))

        let added = await book.add(.init(action: "shell", resource: "rm *", effect: .deny), in: workspace, project: nil)
        #expect(added && book.issue == nil)
        let saved = try #require(PermissionBookWire.state.withLock { $0.files[globalDir] })
        let doc = try OCJSONDocument(saved)
        #expect(doc.value["share"] == "auto")
        #expect(doc.value["permissions"].array.map { $0["resource"] } == ["rm *"])
    }

    @Test func staleLoadDoesNotOverwriteANewerEdit() async throws {
        let globalDir = "/home/.config/opencode"
        PermissionBookWire.state.withLock {
            $0 = .init(files: [globalDir: Data(#"{"permissions":[{"action":"shell","resource":"rm *","effect":"ask"}]}"#.utf8)])
        }
        let (workspace, session) = try makeWorkspace()
        defer { PermissionBookWire.release(); session.retire() }

        let book = OCPermissionBook()
        await book.load(workspace, project: nil)
        let rmEntry = try #require(book.entries?.first { $0.id != "standard.env" })
        #expect(rmEntry.effect == .ask)

        PermissionBookWire.state.withLock { $0.holdRead = globalDir }
        let staleLoad = Task { await book.load(workspace, project: nil) }
        for _ in 0..<200 where PermissionBookWire.gate.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(PermissionBookWire.gate.withLock { $0 != nil })

        await book.choose(.deny, for: rmEntry, in: workspace, project: nil)
        #expect(book.issue == nil)
        let afterEdit = try #require(book.global)
        #expect(book.entries?.first { $0.id != "standard.env" }?.effect == .deny)

        PermissionBookWire.release()
        await staleLoad.value
        #expect(book.global == afterEdit)
        #expect(book.entries?.first { $0.id != "standard.env" }?.effect == .deny)
        #expect(book.issue == nil)
    }
}
