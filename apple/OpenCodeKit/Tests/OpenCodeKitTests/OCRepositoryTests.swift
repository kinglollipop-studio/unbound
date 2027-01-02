import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private let home = "/srv/home"

@Test(arguments: [
    "acme/Widget", "https://github.com/acme/Widget", "github.com/acme/Widget.git", "http://www.github.com/acme/Widget/",
    "git@github.com:acme/Widget.git", "ssh://git@github.com/acme/Widget.git",
    " https://github.com/acme/Widget/pull/12?tab=files#diff "
])
func repositoryLinksNameOneRepository(link: String) throws {
    #expect(try #require(OCRepository(link: link)).slug == "acme/Widget")
}

@Test(arguments: ["", "widget", "https://github.com/acme", "https://example.com/acme/widget", "a/b/c", "acme/..", "-x/widget", "acme/wid'get"])
func unusableRepositoryLinksAreRefused(link: String) {
    #expect(OCRepository(link: link) == nil)
}

@Test func projectConfigurationKeepsRepositoriesAndEverythingElse() throws {
    let source = Data("""
    {
      // Mine
      "model": "omlx/test",
      "references": { "docs": { "path": "../docs" } }
    }
    """.utf8)
    let first = try #require(OCRepository(owner: "Acme", name: "Widget", isPrivate: true, branch: "release/1.2"))
    let second = try #require(OCRepository(owner: "other", name: "widget"))
    let saved = try OCProjectRepositories.adding([first, second, first], to: source, home: home)
    let document = try OCJSONDocument(saved)
    #expect(String(decoding: saved, as: UTF8.self).contains("// Mine"))
    #expect(document.value["model"] == "omlx/test" && document.value["references"]["docs"]["path"] == "../docs")
    #expect(document.value["references"]["Widget"]["path"] == "/srv/home/Repositories/github.com/acme/widget")

    let rows = OCProjectRepositories.rows(in: document)
    #expect(Set(rows.map(\.alias)) == ["Widget", "other-widget"])
    let read = try #require(rows.first { $0.alias == "Widget" }).repository
    #expect(read.slug == "Acme/Widget" && read.branch == "release/1.2")
    #expect(rows.first { $0.alias == "other-widget" }?.repository.branch == nil)
    #expect(try OCProjectRepositories.adding([first], to: saved, home: home) == saved)
}

@Test func aCopyAlreadyOnTheServerStaysWhereItIs() throws {
    let repository = try #require(OCRepository(owner: "acme", name: "widget", branch: "main"))
    let references: OCValue = [
        "widget": repository.reference(folder: "/srv/files/widget"),
        "notes": ["path": "/srv/notes", "description": "My notes"]
    ]
    let document = try OCJSONDocument(Data(OCValue.object(["references": references]).json().utf8))
    let rows = OCProjectRepositories.rows(in: document)
    #expect(rows.map(\.folder) == ["/srv/files/widget"] && rows.first?.repository == repository)
}

@Test func anEmptyProjectConfigurationIsCreated() throws {
    let repository = try #require(OCRepository(owner: "acme", name: "widget", branch: "main"))
    let saved = try OCProjectRepositories.adding([repository], to: Data(), home: home)
    #expect(try OCProjectRepositories.rows(in: OCJSONDocument(saved)).map(\.id) == ["acme/widget"])
}

@Test func copyProgressAndFailuresReadGitsOwnOutput() {
    #expect(OCRepository.progress("Cloning into 'x'...\n") == nil)
    #expect(OCRepository.progress("Receiving objects:   4% (1/20)\rReceiving objects:  50% (10/20)\r") == 0.45)
    #expect(OCRepository.progress("Receiving objects: 100% (20/20), done.\nResolving deltas: 100% (3/3)") == 1)
    #expect(OCRepository.progress("Receiving objects:  50% (10/20)\rReceiving objects:  9") == 0.45)
    #expect(OCRepository.progress("Receiving objects:  50% (10/20)\rReceiving objects:") == 0.45)
    #expect(OCRepository.failure("fatal: could not read Username for 'https://github.com'").contains("Sign in"))
    #expect(OCRepository.failure("fatal: repository 'https://github.com/a/b.git/' not found").contains("can’t find"))
    #expect(OCRepository.failure("sh: 1: git: not found").contains("Git isn’t installed"))
}

@Test func serverCommandsQuoteEveryPath() {
    #expect(OCServerCommand.quote("/a b/it's") == "'/a b/it'\\''s'")
}

@Test func copyTimesComeBackByFolder() {
    let found = OCProjectRepositories.updates("1800000000 /a b/c\n0 /d\nnoise\n")
    #expect(found["/a b/c"] == .some(Date(timeIntervalSince1970: 1_800_000_000)))
    #expect(found.keys.contains("/d") && found["/d"] == .some(nil))
    #expect(found["/missing"] == nil)
}

@Test func signInShowsOnlyACodeForGitHubsOwnPage() {
    let output = """
    ! First copy your one-time code: AB12-CD34
    Open this URL to continue in your web browser: https://github.com/login/device
    """
    #expect(OCGitHub.code(in: output)?.value == "AB12-CD34")
    #expect(OCGitHub.code(in: output.replacingOccurrences(of: "github.com", with: "example.com")) == nil)
    #expect(OCGitHub.code(in: "! First copy your one-time code: AB12-CD34") == nil)
}

@Test func githubSignInToleratesShortServerErrors() {
    #expect(OCGitHub.isTemporary(OCError("Try again.", status: 503)))
    #expect(OCGitHub.isTemporary(OCError("Try again.", status: 500)))
    #expect(OCGitHub.isTemporary(OCError("Try again.", status: 429)))
    #expect(OCGitHub.isTemporary(OCError("Try again.", status: 408)))
    #expect(OCGitHub.isTemporary(URLError(.timedOut)))
    #expect(OCGitHub.isTemporary(URLError(.networkConnectionLost)))
    #expect(!OCGitHub.isTemporary(OCError("Sign in again.", status: 401)))
    #expect(!OCGitHub.isTemporary(OCError("Bad request.", status: 400)))
    #expect(!OCGitHub.isTemporary(URLError(.cancelled)))
    #expect(!OCGitHub.isTemporary(CancellationError()))
}

@Test func githubAccountSeparatesSignedOutFromUnreachable() throws {
    #expect(try OCGitHub.account(.init(exit: 0, output: "acme\n")) == .signedIn("acme"))
    #expect(try OCGitHub.account(.init(exit: 4, output: "")) == .signedOut)
    #expect(try OCGitHub.account(.init(exit: 1, output: "gh: Bad credentials (HTTP 401)")) == .signedOut)
    #expect(try OCGitHub.account(.init(exit: 127, output: "gh: not found")) == .unavailable)
    #expect(throws: OCError.self) { try OCGitHub.account(.init(exit: 1, output: "error connecting to api.github.com")) }
    let rows = try OCGitHub.repositories(.init(exit: 0, output: "[\"acme\",\"widget\",true,\"trunk\"]\nwarning\n"))
    #expect(rows.map(\.slug) == ["acme/widget"] && rows[0].isPrivate && rows[0].branch == "trunk")
    #expect(throws: OCGitHub.SignedOut.self) { try OCGitHub.repositories(.init(exit: 4, output: "")) }
    let missing = #expect(throws: OCError.self) { try OCGitHub.repositories(.init(exit: 127, output: "")) }
    #expect(missing?.errorDescription == OCGitHub.missingTool)
}

@Test @MainActor func connectionsGitHubCheckCanRecoverAndReplaceAStaleAccount() async {
    let failure = await OCConnectionsPage.readGitHub(previous: .loading) { throw URLError(.notConnectedToInternet) }
    if case .failed = failure {} else { Issue.record("Expected GitHub to be unavailable after the first check failed.") }

    let connected = await OCConnectionsPage.readGitHub(previous: failure) { .signedIn("acme") }
    #expect(connected.value == .signedIn("acme"))
    let signedOut = await OCConnectionsPage.readGitHub(previous: connected) { .signedOut }
    #expect(signedOut.value == .signedOut)
    let unreachable = await OCConnectionsPage.readGitHub(previous: connected) { throw URLError(.notConnectedToInternet) }
    #expect(unreachable.value == .signedIn("acme"))
}

@Test func repositorySearchKeepsOwnerPrefixMatchesAndParsesLinks() throws {
    let widget = try #require(OCRepository(owner: "acme", name: "widget"))
    let widgetIOS = try #require(OCRepository(owner: "acme", name: "widget-ios"))
    let web = try #require(OCRepository(owner: "acme", name: "web"))
    let other = try #require(OCRepository(owner: "other", name: "tool"))
    let all = [widget, widgetIOS, web, other]

    #expect(OCRepositoryPicker.matching("acme/w", linked: [], all: all).map(\.id) == ["acme/widget", "acme/widget-ios", "acme/web"])
    #expect(OCRepositoryPicker.matching("acme/widget", linked: [], all: all).map(\.id) == ["acme/widget", "acme/widget-ios"])
    #expect(OCRepositoryPicker.matching("https://github.com/acme/widget/pull/12", linked: [], all: all).map(\.id) == ["acme/widget"])
    #expect(OCRepositoryPicker.matching("", linked: [web], all: all).map(\.id) == ["acme/web", "acme/widget", "acme/widget-ios", "other/tool"])
}

@Test @MainActor func repositoryLookupOnlyClearsTheSubmittedSearch() {
    var search = OCRepositoryPicker.Search()
    search.text = "https://github.com/acme/widget"
    let submitted = search.revision
    search.text = "next repo"
    search.clear(afterLookupAt: submitted)
    #expect(search.text == "next repo")

    search.text = "https://github.com/acme/widget"
    search.clear(afterLookupAt: submitted)
    #expect(search.text == "https://github.com/acme/widget")

    let resubmitted = search.revision
    search.clear(afterLookupAt: resubmitted)
    #expect(search.text.isEmpty)
}

@Test @MainActor func repositoryPickerDropsTheOldAccountsResultsAndSelections() throws {
    let old = try #require(OCRepository(owner: "first", name: "old", isPrivate: true))
    let linked = try #require(OCRepository(owner: "first", name: "linked", isPrivate: true))
    let new = try #require(OCRepository(owner: "second", name: "new", isPrivate: true))
    var selection = OCRepositoryPicker.Selection()
    _ = selection.use(.signedIn("first"))
    selection.all = [old]
    selection.linked = [linked]
    selection.picked = [old, linked]
    #expect(selection.canAdd)

    _ = selection.use(.signedOut)
    #expect(selection.all == nil && selection.linked.isEmpty && selection.picked.isEmpty)
    #expect(!selection.canAdd)
    _ = selection.use(nil)
    _ = selection.use(.signedIn("second"))
    #expect(selection.all == nil && !selection.canAdd)
    selection.picked = [new]
    #expect(!selection.canAdd)
    selection.all = [new]
    #expect(selection.canAdd)

    _ = selection.use(.signedIn("second"))
    #expect(selection.all == [new] && selection.picked == [new])
    #expect(selection.canAdd)

    _ = selection.use(.signedIn("first"))
    #expect(selection.all == nil && selection.picked.isEmpty && !selection.canAdd)
}

@Test @MainActor func aVerifiedLinkCanBeAddedWithoutTheRepositoryList() throws {
    let found = try #require(OCRepository(owner: "acme", name: "widget", isPrivate: true, branch: "main"))
    let unverified = try #require(OCRepository(owner: "acme", name: "other"))
    var selection = OCRepositoryPicker.Selection()
    _ = selection.use(.signedIn("acme"))
    selection.linked = [found]
    selection.picked = [found]
    #expect(selection.all == nil && selection.canAdd)
    selection.picked.append(unverified)
    #expect(!selection.canAdd)

    _ = selection.use(.signedIn("other"))
    #expect(!selection.canAdd && selection.picked.isEmpty)
}

@Test @MainActor func repositoryBackWaitsForThePendingRequest() {
    var dismissals = 0
    OCRepositoryBack.leave(unless: true) { dismissals += 1 }
    #expect(dismissals == 0)
    OCRepositoryBack.leave(unless: false) { dismissals += 1 }
    #expect(dismissals == 1)
}

@Suite(.serialized)
struct OCProjectRepositoriesClientTests {
    @MainActor
    @Test func dismissingThePickerChecksGitHubOnlyIfItsAccountIsUnknown() async throws {
        RepositoryWire.reset(.init())
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        project.replaceAccount(.signedOut)
        project.replaceAccount(nil)
        let found = try await project.github.account()
        project.replaceAccount(found)
        await project.checkAccountIfUnknown()
        #expect(project.account == .signedIn("first"))
        #expect(RepositoryWire.state.withLock { $0.nextRun } == 1)

        // Dismissed before the picker could publish the result.
        project.replaceAccount(nil)
        RepositoryWire.state.withLock { $0.accountResult = .init(exit: 1, output: "HTTP 503") }
        await project.checkAccountIfUnknown()
        #expect(project.account == nil && project.accountIssue != nil)

        RepositoryWire.state.withLock { $0.accountResult = .init(exit: 0, output: "first\n") }
        await project.checkAccountIfUnknown()
        #expect(project.account == found && project.accountIssue == nil)
        #expect(RepositoryWire.state.withLock { $0.nextRun } == 3)
    }

    @MainActor
    @Test func confirmedGitHubSignOutClearsTheAccountEvenWhenTheNextCheckFails() async throws {
        RepositoryWire.reset(.init())
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.checkAccount()
        #expect(project.account == .signedIn("first"))

        RepositoryWire.state.withLock { $0.holdOutputWithText = "first\n" }
        let staleRead = Task { await project.checkAccount() }
        defer {
            RepositoryWire.releaseHeldRead()
            staleRead.cancel()
        }
        for _ in 0..<200 {
            if RepositoryWire.heldRead.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(RepositoryWire.heldRead.withLock { $0 != nil })

        try await project.github.signOut("first")
        project.replaceAccount(nil)
        #expect(project.account == nil)
        await project.checkAccount()
        #expect(project.account == nil && project.accountIssue != nil)

        RepositoryWire.releaseHeldRead()
        await staleRead.value
        #expect(project.account == nil && project.accountIssue != nil)

        RepositoryWire.state.withLock { $0.accountResult = .init(exit: 0, output: "second\n") }
        await project.checkAccount()
        #expect(project.account == .signedIn("second") && project.accountIssue == nil)
    }

    @Test func gitHubSignInStopRetriesWhenTheServerReturns() async throws {
        RepositoryWire.reset(.init(stopFailures: 1))
        let github = OCGitHub(command: OCServerCommand(api: try makeAPI(), directory: RepositoryWire.project))

        await github.stopSignIn("sh_sign_in", until: ContinuousClock.now + .seconds(3), retryDelay: .milliseconds(10))
        #expect(RepositoryWire.state.withLock { $0.deletedRuns } == ["sh_sign_in", "sh_sign_in"])

        await github.stopSignIn("sh_expired", until: ContinuousClock.now)
        #expect(RepositoryWire.state.withLock { $0.deletedRuns } == ["sh_sign_in", "sh_sign_in"])
    }

    @MainActor
    @Test func anAddedRepositoryCanRetryItsCopyAfterTheConnectionDrops() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        RepositoryWire.reset(.init(shellUnavailable: true))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)

        let started = try await project.add([widget])
        #expect(!started)
        let saved = try #require(RepositoryWire.state.withLock { $0.projectFile })
        #expect(try OCProjectRepositories.rows(in: OCJSONDocument(saved)).map(\.id) == [widget.id])
        #expect(RepositoryWire.state.withLock { $0.copyStarts.isEmpty })

        RepositoryWire.state.withLock { $0.shellUnavailable = false }
        await project.refreshCopies(onlyChecking: true)
        #expect(project.rows.first?.copy == .missing(nil))
        let retried = await project.copyAdded([widget])
        #expect(retried)
        #expect(project.rows.first?.copy == .copying(nil))
        #expect(RepositoryWire.state.withLock { $0.copyStarts.count == 1 && $0.projectWrites == 1 })
    }

    @MainActor
    @Test(arguments: [0, 1])
    func aCopyThatAlreadyExitedIsSettledBeforeAddingReturns(exit: Int) async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let output = exit == 0 ? "" : "fatal: authentication failed"
        RepositoryWire.reset(.init(copyResult: .init(exit: exit, output: output)))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)

        let added = try await project.add([widget])

        #expect(added == (exit == 0))
        if exit == 0 {
            #expect(project.rows.first?.copy == .ready(updated: nil))
        } else {
            #expect(project.rows.first?.copy == .missing("Sign in to GitHub to copy this repository."))
        }
        #expect(RepositoryWire.state.withLock { $0.copyStarts.count == 1 && $0.projectWrites == 1 })
    }

    @MainActor
    @Test func pollingKeepsTheErrorFromACopyThatAlreadyExited() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let config = try OCProjectRepositories.adding([widget], to: Data(), home: home)
        let output = "fatal: authentication failed"
        RepositoryWire.reset(.init(projectFile: config, copyResult: .init(exit: 1, output: output), holdOutputWithText: output))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()
        let row = try #require(project.rows.first)

        let copying = Task { await project.copy(row) }
        defer { RepositoryWire.releaseHeldRead(); copying.cancel() }
        for _ in 0..<200 {
            if RepositoryWire.heldRead.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(RepositoryWire.heldRead.withLock { $0 != nil })

        let poll = Task { await project.refreshCopies(onlyChecking: true) }
        // Let an overlapping poll reach the missing shell record while the copy output is held.
        for _ in 0..<200 {
            if project.rows.first?.copy == .missing(nil) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        RepositoryWire.releaseHeldRead()
        await copying.value
        await poll.value

        #expect(project.rows.first?.copy == .missing("Sign in to GitHub to copy this repository."))
    }

    @MainActor
    @Test(arguments: [false, true])
    func onlyACopyForTheSavedFolderCountsAsStarted(hasPath: Bool) async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let folder = widget.folder(home: home)
        let legacy: OCValue = ["unbound": OCRepository.copyKind, "repository": .string(widget.id)]
        let run: OCValue = ["id": "sh_copy", "status": "running",
                            "metadata": hasPath ? widget.copyMetadata(to: folder) : legacy]
        RepositoryWire.reset(.init(running: [run], states: ["sh_copy": run]))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)

        let started = try await project.add([widget])

        #expect(started == hasPath)
        #expect(project.rows.first?.copy == .copying(nil))
        #expect(RepositoryWire.state.withLock { $0.copyStarts.isEmpty && $0.projectWrites == 1 })
    }

    @MainActor
    @Test(arguments: [false, true])
    func aLegacyCopyDoesNotMaskAnExactFolderCopy(exactIsRunning: Bool) async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let legacy: OCValue = ["id": "sh_old", "status": "running",
                               "metadata": ["unbound": OCRepository.copyKind, "repository": .string(widget.id)]]
        let exact: OCValue = ["id": "sh_exact", "status": "running",
                              "metadata": widget.copyMetadata(to: widget.folder(home: home))]
        RepositoryWire.reset(.init(running: [legacy, exact], states: ["sh_old": legacy, "sh_exact": exact],
                                   missingRuns: exactIsRunning ? [] : ["sh_exact"]))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)

        let started = try await project.add([widget])

        #expect(started == exactIsRunning)
        #expect(project.rows.first?.copy == .copying(nil))
        let queried = RepositoryWire.state.withLock { $0.queriedRuns }
        #expect(queried == (exactIsRunning ? ["sh_exact", "sh_exact"] : ["sh_exact", "sh_old", "sh_old"]))
        #expect(RepositoryWire.state.withLock { $0.copyStarts.isEmpty })
    }

    @MainActor
    @Test(arguments: [0, 1])
    func anOlderCopyBlocksCopyingUntilTheDestinationCanBeChecked(exit: Int) async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let folder = "/srv/another project/widget"
        let config: OCValue = ["references": ["widget": widget.reference(folder: folder)]]
        let metadata: OCValue = ["unbound": OCRepository.copyKind, "repository": .string(widget.id)]
        let run: OCValue = ["id": "sh_old", "status": "running", "metadata": metadata]
        RepositoryWire.reset(.init(projectFile: try Data(config.json().utf8), running: [run], states: ["sh_old": run]))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()

        let row = try #require(project.rows.first)
        #expect(row.copy == .copying(nil))
        await project.copy(row)
        #expect(RepositoryWire.state.withLock { $0.copyStarts.isEmpty && $0.checkStarts == 0 })

        RepositoryWire.state.withLock {
            $0.running = []
            $0.states["sh_old"] = ["id": "sh_old", "status": "exited", "exit": .number(Decimal(exit)), "metadata": metadata]
            if exit == 0 { $0.checkOutput = "0 \(folder)\n" }
        }
        await project.refreshCopies(onlyChecking: true)
        #expect(project.rows.first?.copy == (exit == 0 ? .ready(updated: nil) : .missing(nil)))
        #expect(RepositoryWire.state.withLock { $0.copyStarts.isEmpty && $0.checkStarts == 1 })
    }

    @MainActor
    @Test func aCopyInAnotherFolderDoesNotBlockTheCurrentDestination() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let old = widget.folder(home: home)
        let folder = "/srv/another project/widget"
        let config: OCValue = ["references": ["widget": widget.reference(folder: folder)]]
        let otherRun: OCValue = ["id": "sh_other", "status": "running", "metadata": widget.copyMetadata(to: old)]
        RepositoryWire.reset(.init(projectFile: try Data(config.json().utf8), running: [otherRun], states: ["sh_other": otherRun]))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()

        #expect(project.rows.first?.copy == .missing(nil))
        let staleRow = OCProjectRepositories.Row(alias: "widget", folder: old, repository: widget)
        await project.copy(staleRow)

        #expect(project.rows.first?.copy == .copying(nil))
        let start = try #require(RepositoryWire.state.withLock { $0.copyStarts.first })
        #expect(start["metadata"]["repository"].string == widget.id)
        #expect(start["metadata"]["path"].string == folder)
        #expect(start["command"].string == OCRepository.copyCommand(widget.slug, to: folder))
        #expect(RepositoryWire.state.withLock { !$0.queriedRuns.contains("sh_other") })
    }

    @MainActor
    @Test func missingCopyShellFallsBackToFolderCheckAndIgnoresOtherRepositories() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let config = try OCProjectRepositories.adding([widget], to: Data(), home: home)
        let folder = widget.folder(home: home)
        RepositoryWire.reset(.init(
            projectFile: config,
            running: [
                ["id": "sh_copy", "status": "running", "metadata": widget.copyMetadata(to: folder)],
                ["id": "sh_other", "status": "running", "metadata": ["unbound": OCRepository.copyKind, "repository": "other/unrelated", "path": .string(folder)]]
            ],
            missingRuns: ["sh_copy"],
            checkOutput: "1800000000 \(folder)\n"
        ))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()

        #expect(project.loaded)
        #expect(project.copyStatusIssue == nil)
        #expect(!project.isUnsettled)
        #expect(project.rows.first?.copy == .ready(updated: Date(timeIntervalSince1970: 1_800_000_000)))
        let queried = RepositoryWire.state.withLock { $0.queriedRuns }
        #expect(queried.contains("sh_copy"))
        #expect(!queried.contains("sh_other"))

        // If the copy shell disappeared before finishing the clone, the row settles to .missing so the user can retry.
        RepositoryWire.state.withLock {
            $0.running = [["id": "sh_copy2", "status": "running", "metadata": widget.copyMetadata(to: folder)]]
            $0.missingRuns = ["sh_copy2"]
            $0.checkOutput = ""
        }
        await project.refreshCopies()
        #expect(project.copyStatusIssue == nil)
        #expect(!project.isUnsettled)
        #expect(project.rows.first?.copy == .missing(nil))
    }

    @MainActor
    @Test func copyChecksCleanUpOutputAndPollingSkipsSettledRows() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let web = try #require(OCRepository(owner: "acme", name: "web"))
        let config = try OCProjectRepositories.adding([widget, web], to: Data(), home: home)
        let run: OCValue = ["id": "sh_web", "status": "running", "metadata": web.copyMetadata(to: web.folder(home: home))]
        RepositoryWire.reset(.init(
            projectFile: config,
            running: [run],
            states: ["sh_web": run],
            outputs: ["sh_web": "Receiving objects:  50% (10/20)\r"],
            checkOutput: "1800000000 \(widget.folder(home: home))\n"
        ))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()

        #expect(project.rows.first { $0.id == widget.id }?.copy == .ready(updated: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(project.rows.first { $0.id == web.id }?.copy == .copying(0.45))
        let afterLoad = RepositoryWire.state.withLock { ($0.checkStarts, $0.deletedRuns) }
        #expect(afterLoad.0 == 1)
        #expect(afterLoad.1 == ["sh_run1"])

        await project.refreshCopies(onlyChecking: true)
        #expect(RepositoryWire.state.withLock { $0.checkStarts } == 1)
    }

    @MainActor
    @Test(arguments: [true, false]) func onlyAnExposedCopyCompletionMarksTheBook(visible: Bool) async throws {
        let repo = try #require(OCRepository(owner: "acme", name: "widget"))
        let config = try OCProjectRepositories.adding([repo], to: Data(), home: home)
        let folder = repo.folder(home: home)
        let run: OCValue = ["id": "sh_copy", "status": "running", "metadata": repo.copyMetadata(to: folder)]
        RepositoryWire.reset(.init(projectFile: config, running: [run], states: ["sh_copy": run]))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        project.showsCopyFinishing = { visible }
        await project.load()
        #expect(project.rows.first?.copy == .copying(nil))
        #expect(project.rows.first?.copyFinishedAt == nil)

        RepositoryWire.state.withLock {
            $0.running = []
            $0.states["sh_copy"] = ["id": "sh_copy", "status": "exited", "exit": 0]
            $0.checkOutput = "0 \(folder)\n"
        }
        await project.refreshCopies(onlyChecking: true)
        #expect(project.rows.first?.copy == .ready(updated: nil))
        #expect((project.rows.first?.copyFinishedAt != nil) == visible)
        project.showsCopyFinishing = { true }
        await project.refreshCopies()
        #expect((project.rows.first?.copyFinishedAt != nil) == visible)
    }

    @MainActor
    @Test func branchPickerReadsRemoteHeadsAndHandlesAnEmptyRepository() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let row = OCProjectRepositories.Row(alias: "widget", folder: "/srv/team's copy/widget", repository: widget)
        let oid = "1234567890123456789012345678901234567890"
        RepositoryWire.reset(.init(branchOutput: "\(oid)\tHEAD\n\(oid)\trefs/heads/main\n\(oid)\trefs/heads/release/new\nwarning\n"))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        let branches = try await project.branches(of: row)
        #expect(branches == ["main", "release/new"])

        RepositoryWire.state.withLock { $0.branchOutput = "" }
        let empty = try await project.branches(of: row)
        #expect(empty.isEmpty)
        let expected = "git -C \(OCServerCommand.quote(row.folder)) ls-remote --refs origin 'refs/heads/*' 2>/dev/null"
        #expect(RepositoryWire.state.withLock { $0.branchCommands } == [expected, expected])
        #expect(RepositoryWire.state.withLock { $0.deletedRuns } == ["sh_run1", "sh_run2"])
    }

    @MainActor
    @Test func copyStatusFailureKeepsLastProgressUntilPollingRecovers() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let web = try #require(OCRepository(owner: "acme", name: "web"))
        let config = try OCProjectRepositories.adding([widget, web], to: Data(), home: home)
        let run: OCValue = ["id": "sh_web", "status": "running", "metadata": web.copyMetadata(to: web.folder(home: home))]
        RepositoryWire.reset(.init(projectFile: config, running: [run], states: ["sh_web": run],
                                   outputs: ["sh_web": "Receiving objects:  50% (10/20)\r"], checkExit: 1))
        let project = OCProjectRepositories(api: try makeAPI(), directory: RepositoryWire.project, home: home)
        await project.load()

        #expect(project.copyStatusIssue == "The server couldn’t check these repositories.")
        #expect(project.rows.first { $0.id == widget.id }?.copy == .checking)
        #expect(project.rows.first { $0.id == web.id }?.copy == .copying(0.45))
        #expect(project.isUnsettled)

        RepositoryWire.state.withLock { $0.shellUnavailable = true }
        await project.refreshCopies(onlyChecking: true)
        #expect(project.copyStatusIssue?.contains("Couldn’t reach OpenCode") == true)
        #expect(project.rows.first { $0.id == web.id }?.copy == .copying(0.45))

        RepositoryWire.state.withLock {
            $0.shellUnavailable = false
            $0.checkExit = 0
            $0.checkOutput = "0 \(widget.folder(home: home))\n"
        }
        await project.refreshCopies(onlyChecking: true)
        #expect(project.copyStatusIssue == nil)
        #expect(project.rows.first { $0.id == widget.id }?.copy == .ready(updated: nil))
    }

    @MainActor
    @Test func staleLoadFinishingAfterSaveDoesNotOverwriteRows() async throws {
        let widget = try #require(OCRepository(owner: "acme", name: "widget"))
        let web = try #require(OCRepository(owner: "acme", name: "web"))
        let initial = try OCProjectRepositories.adding([widget], to: Data(), home: home)
        RepositoryWire.reset(.init(
            projectFile: initial,
            checkOutput: "1800000000 \(widget.folder(home: home))\n1800000000 \(web.folder(home: home))\n"
        ))
        let api = try makeAPI()
        let project = OCProjectRepositories(api: api, directory: RepositoryWire.project, home: home)
        await project.load()
        #expect(project.rows.map(\.id) == [widget.id])

        let revisionBefore = OCProjectRepositories.Revisions.shared.current(server: api.scopeID, directory: RepositoryWire.project)
        RepositoryWire.state.withLock { $0.holdNextRead = true }
        let staleLoad = Task { await project.load() }
        for _ in 0..<200 {
            if RepositoryWire.heldRead.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(RepositoryWire.heldRead.withLock { $0 != nil })

        try await project.add([web])
        #expect(project.rows.map(\.id) == [web.id, widget.id])
        #expect(OCProjectRepositories.Revisions.shared.current(server: api.scopeID, directory: RepositoryWire.project) > revisionBefore)

        RepositoryWire.releaseHeldRead()
        await staleLoad.value
        #expect(project.rows.map(\.id) == [web.id, widget.id])
    }

    private func makeAPI() throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RepositoryWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://repositories-fixture.invalid")),
                         token: "fixture-only", transport: URLSession(configuration: config))
    }
}

private final class RepositoryWire: URLProtocol {
    struct State: Sendable {
        var projectFile: Data?
        var running: [OCValue] = []
        var states: [String: OCValue] = [:]
        var outputs: [String: String] = [:]
        var missingRuns: Set<String> = []
        var checkOutput = ""
        var checkExit = 0
        var branchOutput = ""
        var branchCommands: [String] = []
        var copyStarts: [OCValue] = []
        var copyResult: OCServerCommand.Result?
        var shellUnavailable = false
        var projectWrites = 0
        var nextRun = 0
        var checkStarts = 0
        var deletedRuns: [String] = []
        var stopFailures = 0
        var queriedRuns: [String] = []
        var holdNextRead = false
        var holdOutputWithText: String?
        var accountResult: OCServerCommand.Result? = .init(exit: 0, output: "first\n")
    }

    struct HeldRead: @unchecked Sendable {
        let source: RepositoryWire
        let url: URL
        let bytes: Data

        func release() { source.finish(url: url, status: 200, bytes: bytes) }
    }

    static let project = "/fixture/project"
    static let state = Mutex(State())
    static let heldRead = Mutex<HeldRead?>(nil)

    static func reset(_ next: State) {
        heldRead.withLock { $0 = nil }
        state.withLock { $0 = next }
    }

    static func releaseHeldRead() {
        let held = heldRead.withLock { current in
            let value = current
            current = nil
            return value
        }
        held?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private enum Outcome {
        case hold(Data)
        case reply(Int, Data)
        case unreachable
    }

    override func startLoading() {
        guard let url = request.url, url.host == "repositories-fixture.invalid",
              let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let body = requestBody()
        let outcome: Outcome = Self.state.withLock { state in
            switch (method, url.path) {
            case ("GET", "/api/config"):
                var entries: [OCValue] = []
                if let file = state.projectFile, let info = try? OCJSONDocument(file).value {
                    entries.append(["type": "document", "path": .string(Self.project + "/opencode.jsonc"), "info": info])
                }
                return .reply(200, Self.json(.array(entries)))
            case ("GET", "/api/fs/read/opencode.jsonc"):
                if state.holdNextRead, let file = state.projectFile {
                    state.holdNextRead = false
                    return .hold(file)
                }
                return state.projectFile.map { .reply(200, $0) } ?? .reply(404, Data())
            case ("GET", "/api/fs/read/opencode.json"):
                return .reply(404, Data())
            case ("POST", "/api/experimental/fs/write"):
                guard let body else { return .reply(400, Data()) }
                state.projectWrites += 1
                state.projectFile = body
                return .reply(204, Data())
            case ("GET", "/api/shell"):
                if state.shellUnavailable { return .unreachable }
                return .reply(200, Self.json(["data": .array(state.running)]))
            case ("POST", "/api/shell"):
                guard let body, let start = try? JSONDecoder().decode(OCValue.self, from: body),
                      let command = start["command"].string else { return .reply(400, Data()) }
                state.nextRun += 1
                let id = "sh_run\(state.nextRun)"
                if start["metadata"]["unbound"] == OCRepository.copyKind {
                    state.copyStarts.append(start)
                    if let result = state.copyResult, let exit = result.exit {
                        state.outputs[id] = result.output
                        if exit == 0, let folder = start["metadata"]["path"].string {
                            state.checkOutput += "0 \(folder)\n"
                        }
                        return .reply(200, Self.json(["data": ["id": .string(id), "status": "exited",
                                                              "exit": .number(Decimal(exit)), "metadata": start["metadata"]]]))
                    }
                    let run: OCValue = ["id": .string(id), "status": "running", "metadata": start["metadata"]]
                    state.running.append(run)
                    state.states[id] = run
                    return .reply(200, Self.json(["data": run]))
                }
                let exit: Int
                if command.hasPrefix("gh api user ") {
                    guard let result = state.accountResult, let code = result.exit else { return .unreachable }
                    state.outputs[id] = result.output
                    exit = code
                } else if command.hasPrefix("gh auth logout ") {
                    state.accountResult = nil
                    exit = 0
                } else if command.contains("ls-remote") {
                    state.branchCommands.append(command)
                    state.outputs[id] = state.branchOutput
                    exit = 0
                } else {
                    state.checkStarts += 1
                    state.outputs[id] = state.checkOutput
                    exit = state.checkExit
                }
                return .reply(200, Self.json(["data": ["id": .string(id), "status": "exited", "exit": .number(Decimal(exit)), "metadata": [:]]]))
            case ("GET", let path) where path.hasPrefix("/api/shell/") && path.hasSuffix("/output"):
                let id = String(path.dropFirst("/api/shell/".count).dropLast("/output".count))
                state.queriedRuns.append(id)
                if state.missingRuns.contains(id) { return .reply(404, Data()) }
                let full = state.outputs[id] ?? ""
                let cursor = Int(query.first { $0.name == "cursor" }?.value ?? "0") ?? 0
                let size = full.utf8.count
                let slice = cursor < size ? String(decoding: Data(full.utf8.dropFirst(cursor)), as: UTF8.self) : ""
                let bytes = Self.json(["data": ["output": .string(slice), "cursor": .number(Decimal(max(cursor, size))), "size": .number(Decimal(size))]])
                if state.holdOutputWithText == full {
                    state.holdOutputWithText = nil
                    return .hold(bytes)
                }
                return .reply(200, bytes)
            case ("GET", let path) where path.hasPrefix("/api/shell/"):
                let id = String(path.dropFirst("/api/shell/".count))
                state.queriedRuns.append(id)
                if state.missingRuns.contains(id) { return .reply(404, Data()) }
                guard let run = state.states[id] else { return .reply(404, Data()) }
                return .reply(200, Self.json(["data": run]))
            case ("DELETE", let path) where path.hasPrefix("/api/shell/"):
                state.deletedRuns.append(String(path.dropFirst("/api/shell/".count)))
                if state.stopFailures > 0 {
                    state.stopFailures -= 1
                    return .unreachable
                }
                return .reply(204, Data())
            default:
                return .reply(404, Data())
            }
        }
        switch outcome {
        case .hold(let bytes):
            Self.heldRead.withLock { $0 = HeldRead(source: self, url: url, bytes: bytes) }
        case .reply(let status, let bytes):
            finish(url: url, status: status, bytes: bytes)
        case .unreachable:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    private func finish(url: URL, status: Int, bytes: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ value: OCValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            result.append(contentsOf: buffer.prefix(read))
        }
        return result
    }
}

@Test func repositoryRemoveAndBranchChangesRefuseChangedReferences() throws {
    let widget = try #require(OCRepository(owner: "acme", name: "widget", branch: "main"))
    let other = try #require(OCRepository(owner: "other", name: "widget", branch: "main"))
    let original = try OCProjectRepositories.adding([widget], to: Data("{\n  // Keep\n  \"model\": \"omlx/test\"\n}\n".utf8), home: home)
    let originalDoc = try OCJSONDocument(original)
    let row = try #require(OCProjectRepositories.rows(in: originalDoc).first)

    let branched = try OCProjectRepositories.settingBranch("release/2", for: row, in: original)
    #expect(try OCProjectRepositories.rows(in: OCJSONDocument(branched)).first?.repository.branch == "release/2")
    let removed = try OCProjectRepositories.removing(row, from: original)
    #expect(try OCProjectRepositories.rows(in: OCJSONDocument(removed)).isEmpty)
    #expect(String(decoding: removed, as: UTF8.self).contains("// Keep"))

    let replacedByOther = try OCJSONDocument(original).editing(["references", row.alias],
                                                               value: other.reference(folder: other.folder(home: home)))
    let replacedByLocal = try OCJSONDocument(original).editing(["references", row.alias],
                                                               value: ["path": "../widget", "description": "Local notes"])
    let movedFolder = try OCJSONDocument(original).editing(["references", row.alias],
                                                           value: widget.reference(folder: "/srv/other/widget"))

    for changed in [removed, replacedByOther, replacedByLocal, movedFolder, Data()] {
        let removeError = #expect(throws: OCError.self) { _ = try OCProjectRepositories.removing(row, from: changed) }
        #expect(removeError?.status == 409)
        let branchError = #expect(throws: OCError.self) { _ = try OCProjectRepositories.settingBranch("dev", for: row, in: changed) }
        #expect(branchError?.status == 409)
    }
}
