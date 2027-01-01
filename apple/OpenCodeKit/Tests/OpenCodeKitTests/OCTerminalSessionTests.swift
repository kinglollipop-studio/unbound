import Foundation
import Observation
import Testing
import WebKit
@testable import OpenCodeKit

@MainActor
@Test func leavingTheTerminalKeepsItsShellAndReturnsWhereItStopped() async throws {
    let backend = TerminalFixture()
    let terminal = OCTerminalSession(pty: backend)
    let viewer = UUID()
    terminal.display.ready?()
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live }

    terminal.hide(from: viewer, returning: true)
    #expect(terminal.state == .paused)
    #expect(terminal.isRunning)
    #expect(terminal.hasTranscript)
    terminal.input("ignored")

    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live }
    #expect(terminal.notice == "Reconnected, still running")
    #expect(backend.cursors == [nil, 17])
    #expect(backend.created == 1)
    #expect(backend.removals == 0)
    #expect(backend.sent.isEmpty)
    terminal.end()
}

@MainActor
@Test func anEmptyTerminalDisplayAsksForTheWholeTranscript() async throws {
    let backend = TerminalFixture()
    let terminal = OCTerminalSession(pty: backend)
    let viewer = UUID()
    terminal.display.ready?()
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live }

    terminal.hide(from: viewer)
    terminal.displayClosed(for: viewer)
    terminal.show(in: viewer)
    #expect(terminal.state == .paused)
    terminal.display.ready?()
    try await terminalWait { terminal.state == .live }
    #expect(backend.cursors == [nil, nil])
    #expect(terminal.notice == nil)
    terminal.end()
}

@MainActor
@Test func anExitedShellRestoresCopyableOutputInANewDisplay() async throws {
    let backend = TerminalFixture()
    backend.holdsStatus = true
    let terminal = OCTerminalSession(pty: backend, running: "pty_fixture")
    let viewer = UUID()
    let original = terminal.display.makeView()
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live && backend.receiving }

    backend.deliverOutput("\u{1b}[32mBuild café finished\u{1b}[0m\r\n")
    try await terminalWait { backend.receiving }
    backend.failReceive()
    try await terminalWait { backend.checkingStatus }
    backend.resolveStatus(.exited(0))
    try await terminalWait { !terminal.isRunning && !terminal.hasPendingRemoval }

    terminal.hide(from: viewer)
    #expect(terminal.display.remove(original))
    terminal.displayClosed(for: viewer)
    let reopened = terminal.display.makeView()
    defer { _ = terminal.display.remove(reopened) }
    terminal.show(in: viewer)

    let part = TerminalDisplay.CopiedPart.currentBuffer.rawValue
    try await terminalWait {
        let text = try? await reopened.callAsyncJavaScript("return window.shell.copy(part)",
                                                          arguments: ["part": part], in: nil, contentWorld: .page) as? String
        return text == "Build café finished"
    }
    #expect(backend.cursors == [nil])
}

@MainActor
@Test func aLoginTerminalReportsExitWithoutKeepingAnotherTranscriptOrDeletingItself() async throws {
    let backend = TerminalFixture()
    backend.holdsStatus = true
    var exit: OCPty.Status?
    let terminal = OCTerminalSession(pty: backend, running: "pty_fixture", onLoginExit: { exit = $0 })
    let viewer = UUID()
    let original = terminal.display.makeView()
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live && backend.receiving }
    backend.deliverOutput("invented sign-in output\r\n")
    try await terminalWait { backend.receiving }
    backend.failReceive()
    try await terminalWait { backend.checkingStatus }
    backend.resolveStatus(.exited(0))
    try await terminalWait { exit == .exited(0) }
    #expect(backend.removals == 0)

    #expect(terminal.display.remove(original))
    terminal.displayClosed(for: viewer)
    let reopened = terminal.display.makeView()
    defer { _ = terminal.display.remove(reopened) }
    terminal.show(in: viewer)
    terminal.display.ready?()
    #expect(!terminal.hasTranscript)
}

@MainActor
@Test(arguments: [false, true])
func hidingTheTerminalWarnsAboutDiscardedInput(inFlight: Bool) async throws {
    let backend = TerminalFixture()
    backend.holdsSend = inFlight
    let terminal = OCTerminalSession(pty: backend, running: "pty_fixture")
    let viewer = UUID()
    terminal.display.ready?()
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live }

    terminal.input("uncertain")
    if inFlight { try await terminalWait { backend.sending } }
    terminal.hide(from: viewer, returning: inFlight)
    #expect(terminal.notice == "The connection dropped. Check your last command before repeating it.")

    backend.holdsSend = false
    terminal.show(in: viewer)
    try await terminalWait { terminal.state == .live }
    #expect(terminal.notice == "The connection dropped. Check your last command before repeating it.")
    terminal.input("new input")
    try await terminalWait { backend.sent.last == "new input" }
    #expect(backend.sent == (inFlight ? ["uncertain", "new input"] : ["new input"]))
    terminal.end()
}

@MainActor
@Test func aBriefSecondDisplayHandsTheShellBack() {
    let display = TerminalDisplay()
    var emptied = 0
    display.emptied = { emptied += 1 }
    let first = display.makeView()
    let second = display.makeView()
    #expect(emptied == 2)
    // The first view is still on screen, so it starts again instead of going dead.
    #expect(!display.remove(second))
    #expect(emptied == 3)
    #expect(display.remove(first))
    #expect(emptied == 3)

    // A view that was already replaced closes without disturbing the current one.
    let replaced = display.makeView()
    let current = display.makeView()
    #expect(!display.remove(replaced))
    #expect(emptied == 5)
    #expect(display.remove(current))
}

@MainActor
@Test func aSecondViewTakesOverTheShell() async throws {
    let backend = TerminalFixture()
    let terminal = OCTerminalSession(pty: backend)
    let (first, second) = (UUID(), UUID())
    terminal.display.ready?()
    terminal.show(in: first)
    try await terminalWait { terminal.state == .live }
    terminal.show(in: second)
    #expect(terminal.viewer == second)
    // The first view closing late must not disconnect the second.
    terminal.hide(from: first)
    terminal.displayClosed(for: first)
    try await terminalWait { terminal.state == .live }
    #expect(terminal.viewer == second)
    #expect(backend.removals == 0)
    terminal.end()
}

@MainActor
@Test func terminalExitQuiescesResizeAndInputBeforeCheckingStatus() async throws {
    let backend = TerminalFixture()
    backend.holdsResize = true
    backend.holdsStatus = true
    let terminal = OCTerminalSession(pty: backend)
    terminal.display.ready?()
    terminal.display.resize?(24, 80)
    terminal.show(in: UUID())
    try await terminalWait { backend.receiving && backend.resizing }

    backend.failReceive()
    try await terminalWait { backend.checkingStatus }
    #expect(terminal.state == .checking)
    terminal.input("more input")
    terminal.display.resize?(30, 100)
    backend.failResize()

    backend.resolveStatus(.exited(255))
    try await terminalWait { !terminal.busy && !terminal.isRunning && !terminal.hasPendingRemoval }
    #expect(backend.sent.isEmpty)
    #expect(backend.resizeCount == 1)
    #expect(backend.lookups == 1)
    #expect(terminal.statusMessage == "Shell exited (255).")
    #expect(terminal.hasTranscript)
}

@MainActor
@Test func terminalEndWinsOverAnOutstandingStatusCheck() async throws {
    let backend = TerminalFixture()
    backend.holdsStatus = true
    let terminal = OCTerminalSession(pty: backend)
    terminal.display.ready?()
    terminal.show(in: UUID())
    try await terminalWait { backend.receiving }
    backend.failReceive()
    try await terminalWait { backend.checkingStatus }

    terminal.end()
    try await terminalWait { !terminal.busy && !terminal.hasPendingRemoval }
    backend.resolveStatus(.exited(255))
    try await terminalWait { backend.statusReturned }
    #expect(terminal.statusMessage == "Terminal closed.")
}

@MainActor
@Test func anUnreachableServerNeverEndsTheShell() async throws {
    let backend = TerminalFixture()
    let terminal = OCTerminalSession(pty: backend, retryDelay: .milliseconds(1))
    terminal.display.ready?()
    terminal.show(in: UUID())
    try await terminalWait { terminal.state == .live && backend.receiving }

    backend.offline = true
    backend.failReceive()
    try await terminalWait { terminal.needsReconnect && terminal.state == .paused && backend.lookups == 4 }
    #expect(terminal.isRunning)
    #expect(terminal.hasTranscript)
    #expect(backend.cursors == [nil, 17, 17, 17])
    #expect(backend.removals == 0)

    backend.offline = false
    terminal.reconnect()
    try await terminalWait { terminal.state == .live }
    #expect(!terminal.needsReconnect)
    #expect(backend.cursors == [nil, 17, 17, 17, 17])
    #expect(backend.created == 1)
    terminal.end()
}

@MainActor
@Test func reconnectDuringCheckingRestartsImmediately() async throws {
    let backend = TerminalFixture()
    backend.holdsStatus = true
    let terminal = OCTerminalSession(pty: backend, retryDelay: .seconds(30))
    terminal.display.ready?()
    terminal.show(in: UUID())
    try await terminalWait { terminal.state == .live && backend.receiving }

    backend.failReceive()
    try await terminalWait { backend.checkingStatus && terminal.state == .checking }

    terminal.reconnect()
    try await terminalWait { terminal.state == .live }
    #expect(!terminal.needsReconnect)
    #expect(backend.removals == 0)
    backend.resolveStatus(.running)
    terminal.end()
}

@MainActor
@Test func reopeningAfterFailedLoadDoesNotDuplicateOpenShells() async throws {
    let backend = TerminalFixture()
    backend.failRunning = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open(startingShell: false)
    #expect(shells.sessions.isEmpty)

    backend.failRunning = false
    shells.start()
    let session = try #require(shells.selected)
    try await terminalWait { session.ptyID == "pty_fixture" }

    backend.shells = [.init(id: "pty_fixture", destination: nil)]
    await shells.open()
    #expect(shells.sessions.count == 1)
    #expect(shells.selected === session)
}

@MainActor
@Test(arguments: [false, true])
func openingTheTerminalWaitsForASuccessfulList(hasRunningShell: Bool) async throws {
    let backend = TerminalFixture()
    backend.failRunning = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    #expect(shells.listFailed)
    #expect(shells.sessions.isEmpty)
    #expect(backend.created == 0)

    backend.failRunning = false
    if hasRunningShell { backend.shells = [.init(id: "pty_existing", destination: nil)] }
    await shells.open()
    #expect(!shells.listFailed)
    #expect(shells.sessions.count == 1)
    if hasRunningShell {
        #expect(shells.selected?.ptyID == "pty_existing")
        #expect(backend.created == 0)
    } else {
        try await terminalWait { shells.selected?.ptyID == "pty_fixture" }
        #expect(backend.created == 1)
    }
}

@MainActor
@Test func reopeningWhileCreateIsInFlightDoesNotDuplicateShell() async throws {
    let backend = TerminalFixture()
    backend.holdsRunning = true
    backend.holdsCreate = true
    let shells = OCTerminalShells(pty: backend)
    let opening = Task { await shells.open(startingShell: false) }
    try await terminalWait { backend.loadingRunning }

    shells.start()
    let created = try #require(shells.selected)
    try await terminalWait { backend.creating }

    backend.resolveRunning([.init(id: "pty_fixture", destination: nil)])
    let opened = await opening.value
    #expect(opened == .opened)
    backend.resolveCreate("pty_fixture")
    try await terminalWait { shells.sessions.count == 1 }
    #expect(shells.selected === created)
    #expect(backend.removals == 0)
}

@MainActor
@Test func aLostCreateReplyRecoversItsMarkedShell() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.shells = [.init(id: "pty_existing", destination: host)]
    backend.holdsCreate = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open()

    shells.start(connectingTo: host)
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    let title = try #require(backend.createTitle)
    backend.shells += [.init(id: "pty_other", destination: host), .init(id: "pty_created", destination: host, title: title)]
    backend.failCreate()
    try await terminalWait { !terminal.busy }

    #expect(shells.selected === terminal)
    #expect(terminal.state == .paused)
    #expect(terminal.ptyID == "pty_created")
    #expect(Set(shells.sessions.compactMap(\.ptyID)) == ["pty_existing", "pty_other", "pty_created"])
    #expect(shells.sessions.count == 3)
    #expect(backend.created == 1)
    #expect(backend.removals == 0)
}

@MainActor
@Test(arguments: [false, true])
func endingAStartingShellStillClosesItAfterALostReply(refreshBeforeReply: Bool) async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one", user: "builder"))
    backend.shells = [.init(id: "pty_other", destination: host)]
    backend.holdsCreate = true
    backend.holdsRemoval = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open()

    shells.start(connectingTo: host)
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    let title = try #require(backend.createTitle)
    shells.close(terminal)
    backend.shells.append(.init(id: "pty_created", destination: host, title: title))
    if refreshBeforeReply {
        await shells.open(matching: host)
        #expect(terminal.ptyID == "pty_created")
        #expect(shells.sessions.filter { $0.ptyID == "pty_created" }.count == 1)
        #expect(shells.selected?.ptyID == "pty_other")
        backend.failRunning = true
    }
    backend.failCreate()
    try await terminalWait { backend.removing || !terminal.busy }

    #expect(backend.removing)
    #expect(terminal.ptyID == "pty_created")
    #expect(terminal.statusMessage == "Closing shell")
    #expect(shells.sessions.contains { $0 === terminal })
    #expect(shells.sessions.filter { $0.ptyID == "pty_created" }.count == 1)

    backend.resolveRemoval()
    try await terminalWait { !terminal.busy }
    #expect(backend.removedIDs == ["pty_created"])
    #expect(shells.sessions.count == 1)
    #expect(shells.sessions.first?.ptyID == "pty_other")
}

@MainActor
@Test(arguments: [false, true])
func aClosedStartingShellIsRecoveredWhenTheListReturns(retryClose: Bool) async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.holdsCreate = true
    backend.holdsRemoval = true
    let shells = OCTerminalShells(pty: backend)
    shells.start(connectingTo: host)
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    let title = try #require(backend.createTitle)

    shells.close(terminal)
    backend.failRunning = true
    backend.failCreate()
    try await terminalWait { !terminal.busy }

    #expect(terminal.hasPendingRemoval)
    #expect(shells.selected === terminal)
    #expect(terminal.statusMessage == "OpenCode did not confirm that the terminal closed.")
    #expect(backend.removals == 0)

    backend.failRunning = false
    backend.shells = [.init(id: "pty_created", destination: host, title: title),
                      .init(id: "pty_other", destination: host)]
    if retryClose {
        terminal.remove()
    } else {
        let opened = await shells.open(matching: host)
        #expect(opened == .opened)
        #expect(shells.selected?.ptyID == "pty_other")
    }
    try await terminalWait { backend.removing }
    #expect(shells.sessions.first { $0.ptyID == "pty_created" } === terminal)
    #expect(shells.sessions.count == 2)
    #expect(!terminal.isRunning)

    backend.resolveRemoval()
    try await terminalWait { !terminal.busy }
    #expect(backend.removedIDs == ["pty_created"])
    #expect(shells.sessions.compactMap(\.ptyID) == ["pty_other"])
}

@MainActor
@Test(arguments: [false, true])
func anUnconfirmedCreateIsCheckedAgain(retry: Bool) async throws {
    let backend = TerminalFixture()
    backend.shells = [.init(id: "pty_existing", destination: nil)]
    backend.holdsCreate = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open()

    shells.start()
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    let title = try #require(backend.createTitle)
    backend.failRunning = true
    backend.failCreate()
    try await terminalWait { !terminal.busy }
    #expect(terminal.state == .unconfirmed)
    #expect(terminal.ptyID == nil)

    if retry {
        shells.start()
        try await terminalWait { !shells.opening }
        #expect(backend.created == 1)
    }

    backend.failRunning = false
    backend.shells.append(.init(id: "pty_created", destination: nil, title: title))
    if retry {
        shells.start()
        try await terminalWait { !shells.opening }
    } else {
        await shells.open()
    }
    #expect(shells.selected === terminal)
    #expect(terminal.ptyID == "pty_created")
    #expect(backend.created == 1)
    #expect(backend.removals == 0)
}

@MainActor
@Test(arguments: [false, true], [false, true])
func aLostCreateReplyDoesNotClaimAnUncertainShell(closeWhileStarting: Bool, duplicateTitle: Bool) async throws {
    let backend = TerminalFixture()
    backend.holdsCreate = true
    let shells = OCTerminalShells(pty: backend)
    shells.start()
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    backend.shells = [.init(id: "pty_other", destination: nil, title: "Another shell")]
    if duplicateTitle {
        let title = try #require(backend.createTitle)
        backend.shells = [.init(id: "pty_first", destination: nil, title: title), .init(id: "pty_second", destination: nil, title: title)]
    }
    if closeWhileStarting { shells.close(terminal) }
    backend.failCreate()
    try await terminalWait { !terminal.busy }

    #expect(terminal.ptyID == nil)
    #expect(backend.removals == 0)
    #expect(shells.sessions.compactMap(\.ptyID) == backend.shells.map(\.id))
    if closeWhileStarting {
        #expect(shells.selected == nil)
    } else {
        #expect(shells.selected === terminal)
        #expect(terminal.state == .unconfirmed)
    }
}

@MainActor
@Test func aRefusedCreateEndsWithoutLookingForAShell() async throws {
    let backend = TerminalFixture()
    backend.holdsCreate = true
    let shells = OCTerminalShells(pty: backend)
    shells.start()
    let terminal = try #require(shells.selected)
    try await terminalWait { backend.creating }
    backend.failCreate(OCError("Refused", status: 400))
    try await terminalWait { !terminal.busy }
    #expect(terminal.state == .ended("OpenCode could not open a terminal in this project."))
    #expect(shells.sessions.count == 1 && backend.removals == 0)
}

@MainActor
@Test func supersededWebViewCannotStealNavigationOrFailActiveDisplay() throws {
    let display = TerminalDisplay()
    let first = display.makeView()
    let second = display.makeView()
    let url = try #require(TerminalDisplay.pageURL)

    #expect(!display.allowsNavigation(for: first, url: url, isMainFrame: true))
    #expect(display.allowsNavigation(for: second, url: url, isMainFrame: true))
    #expect(!display.allowsNavigation(for: second, url: url, isMainFrame: true))

    display.webView(first, didFailProvisionalNavigation: nil, withError: URLError(.cannotConnectToHost))
    display.webView(first, didFail: nil, withError: URLError(.cannotConnectToHost))
    #expect(!display.unavailable)
    display.webView(second, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
    #expect(!display.unavailable)
    display.webView(second, didFail: nil, withError: URLError(.cannotConnectToHost))
    #expect(display.unavailable)
}

@MainActor
@Test func selectionMenuStaysInsideTerminalHeight() {
    #expect(OCTerminal.selectionMenuOffset(for: .init(top: 150, bottom: 200), in: 400) == 90)
    #expect(OCTerminal.selectionMenuOffset(for: .init(top: 8, bottom: 24), in: 400) == 40)
    #expect(OCTerminal.selectionMenuOffset(for: .init(top: 8, bottom: 392), in: 400) == 348)
    #expect(OCTerminal.selectionMenuOffset(for: .init(top: 8, bottom: 92), in: 100) == 48)
    #expect(OCTerminal.selectionMenuOffset(for: .init(top: 8, bottom: 30), in: 40) == 8)
}

@MainActor
@Test func copyingTheCurrentBufferDisclosesTheScrollbackLimit() {
    #expect(OCTerminal.copyBufferTitle == "Copy current buffer")
    #expect(OCTerminal.copyFeedback(for: .currentBuffer, copied: true) == "Copied. Scrollback holds up to 3,000 lines.")
    #expect(OCTerminal.copyFeedback(for: .selection, copied: true) == "Copied")
    #expect(OCTerminal.copyFeedback(for: .currentBuffer, copied: false) == "No text to copy")
}

@MainActor
@Test func closingAShellShowsProgressUntilOpenCodeConfirms() async throws {
    let backend = TerminalFixture()
    backend.shells = [.init(id: "pty_fixture", destination: nil)]
    backend.holdsRemoval = true
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let terminal = try #require(shells.selected)

    shells.close(terminal)
    try await terminalWait { backend.removing }
    #expect(terminal.statusMessage == "Closing shell")
    #expect(shells.selected === terminal)

    backend.resolveRemoval()
    try await terminalWait { !terminal.busy }
    #expect(terminal.statusMessage == "Terminal closed.")
    #expect(shells.sessions.isEmpty)
}

@MainActor
@Test(arguments: [false, true])
func aDelayedInventoryCannotRestoreAClosedShell(recoveringCreate: Bool) async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    let closed = OCPty.Shell(id: "pty_closed", destination: host)
    backend.shells = [closed]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let closing = try #require(shells.selected)

    let (listing, listed) = AsyncStream<Void>.makeStream()
    backend.holdsRunning = true
    backend.onHeldInventory = { listed.finish() }
    let recovery: OCTerminalSession?
    let lookup: Task<OCTerminalShells.Opening, Never>?
    if recoveringCreate {
        backend.createError = URLError(.networkConnectionLost)
        shells.start()
        let created = try #require(shells.selected)
        recovery = created
        lookup = nil
    } else {
        recovery = nil
        lookup = Task { await shells.open(matching: host) }
    }
    for await _ in listing {}

    let (removal, removed) = AsyncStream<Void>.makeStream()
    withObservationTracking { _ = shells.sessions } onChange: { removed.finish() }
    shells.close(closing)
    for await _ in removal {}

    let (recoveryChanges, recovered) = AsyncStream<Void>.makeStream()
    if let recovery {
        withObservationTracking { _ = recovery.busy } onChange: { recovered.finish() }
    } else { recovered.finish() }
    backend.resolveRunning([closed, .init(id: "pty_other", destination: nil)])
    for await _ in recoveryChanges {}
    if let lookup {
        let result = await lookup.value
        #expect(result == .unmatched)
    }
    #expect(backend.removedIDs == ["pty_closed"])
    #expect(shells.sessions.compactMap(\.ptyID) == ["pty_other"])
}

@MainActor
@Test func aFailedCloseStaysListedUntilItIsConfirmed() async throws {
    let backend = TerminalFixture()
    backend.failedRemovals = 1
    let shells = OCTerminalShells(pty: backend)
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    shells.start(connectingTo: host)
    let terminal = try #require(shells.selected)
    terminal.display.ready?()
    terminal.show(in: UUID())
    try await terminalWait { terminal.state == .live }

    shells.close(terminal)
    try await terminalWait { !terminal.busy }
    #expect(terminal.statusMessage == "OpenCode did not confirm that the terminal closed.")
    #expect(terminal.hasPendingRemoval)
    #expect(shells.sessions.count == 1)

    terminal.remove()
    #expect(terminal.statusMessage == "Closing shell")
    try await terminalWait { shells.sessions.isEmpty }
    #expect(shells.selectedID == nil)
    #expect(backend.destinations == [host])
}

@MainActor
@Test func openingTheTerminalReturnsToRunningShells() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one", user: "builder"))
    backend.shells = [.init(id: "pty_one", destination: nil), .init(id: "pty_two", destination: host)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    #expect(shells.sessions.count == 2)
    #expect(shells.selected?.destination == host)
    #expect(shells.sessions.map { shells.name(of: $0, host: "Home") } == ["Home", "builder@studio-one"])
    #expect(backend.created == 0)

    shells.start()
    #expect(shells.sessions.map { shells.name(of: $0, host: "Home") } == ["Home 1", "builder@studio-one", "Home 2"])
    await shells.open()
    #expect(shells.sessions.count == 3)
}

@MainActor
@Test func anSSHShortcutOnlySelectsARunningShellForItsFullDestination() async throws {
    let backend = TerminalFixture()
    let alias = try #require(OCPty.SSHDestination(host: "studio-one"))
    let otherAccount = try #require(OCPty.SSHDestination(host: "studio-one", user: "builder"))
    backend.shells = [.init(id: "pty_alias", destination: alias), .init(id: "pty_builder", destination: otherAccount)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open(matching: alias)
    let matching = try #require(shells.selected)
    #expect(matching.ptyID == "pty_alias")

    matching.end()
    try await terminalWait { !matching.busy }
    let result = await shells.open(matching: alias)
    #expect(result == .unmatched)
    #expect(shells.selected === matching)
    #expect(shells.sessions.last?.ptyID == "pty_builder")
    #expect(backend.created == 0)
}

@MainActor
@Test func anSSHShortcutFindsAShellStartedAfterTheInventoryWasLoaded() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one", user: "builder"))
    backend.shells = [.init(id: "pty_local", destination: nil)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let local = try #require(shells.selected)

    backend.shells.append(.init(id: "pty_remote", destination: host))
    let opened = await shells.open(matching: host)

    #expect(opened == .opened)
    #expect(shells.selected?.ptyID == "pty_remote")
    #expect(shells.sessions.contains { $0 === local })
    #expect(backend.created == 0 && backend.removals == 0)
}

@MainActor
@Test(arguments: [false, true])
func anSSHShortcutSkipsACachedShellMissingFromTheList(hasReplacement: Bool) async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one", user: "builder"))
    backend.shells = [.init(id: "pty_old", destination: host)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open(matching: host)
    let old = try #require(shells.selected)
    #expect(old.state == .paused)

    backend.shells = hasReplacement ? [.init(id: "pty_new", destination: host)] : []
    let opened = await shells.open(matching: host)

    #expect(opened == (hasReplacement ? .opened : .unmatched))
    #expect(shells.selected?.ptyID == (hasReplacement ? "pty_new" : "pty_old"))
    #expect(shells.sessions.contains { $0 === old })
    #expect(backend.created == 0 && backend.removals == 0)
}

@MainActor
@Test func cancellingAnUnmatchedSSHShortcutKeepsTheRegularTerminalSelection() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.shells = [.init(id: "pty_first", destination: nil), .init(id: "pty_last", destination: nil)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let first = try #require(shells.sessions.first)
    shells.selectedID = first.id

    let result = await shells.open(matching: host)
    #expect(result == .unmatched)
    #expect(OCTerminal.Shortcut.unmatched.selected(in: shells) == nil)
    await shells.open()
    #expect(shells.selected === first)
}

@MainActor
@Test(arguments: [false, true])
func anSSHShortcutKeepsAnEndedShellWhenConnecting(lookupFails: Bool) async throws {
    let backend = TerminalFixture()
    backend.createError = OCError("Refused", status: 400)
    let shells = OCTerminalShells(pty: backend)
    shells.start()
    let previous = try #require(shells.selected)
    try await terminalWait { !previous.busy }
    guard case .ended = previous.state else { Issue.record("Expected an ended shell"); return }

    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.failRunning = lookupFails
    let result = await shells.open(matching: host)
    #expect(result == (lookupFails ? .failed : .unmatched))
    var shortcut: OCTerminal.Shortcut = lookupFails ? .failed : .unmatched
    shortcut.prepareToStart(in: shells)
    shells.start(connectingTo: host)
    #expect(shortcut.selected(in: shells)?.destination == host)
    #expect(shells.sessions.contains { $0 === previous })
}

@MainActor
@Test func anSSHShortcutPrefersAListedShellOverAnUnconfirmedAttempt() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.shells = [.init(id: "pty_running", destination: host)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()

    backend.createError = URLError(.networkConnectionLost)
    shells.start(connectingTo: host)
    let attempt = try #require(shells.selected)
    let (changes, changed) = AsyncStream<Void>.makeStream()
    withObservationTracking { _ = attempt.state } onChange: { changed.finish() }
    for await _ in changes {}
    #expect(attempt.state == .unconfirmed)

    let result = await shells.open(matching: host)
    #expect(result == .opened)
    #expect(shells.selected?.ptyID == "pty_running")
}

@MainActor
@Test func shellChangesAreDisabledWhileCheckingAnSSHShortcut() async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.shells = [.init(id: "pty_first", destination: nil), .init(id: "pty_second", destination: nil)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let current = try #require(shells.selected)
    let other = try #require(shells.sessions.first { $0 !== current })
    var shortcut = OCTerminal.Shortcut.checking

    #expect(!shortcut.canChangeShell(for: host))
    shortcut.select(other.id, in: shells, for: host)
    #expect(shells.selected === current)

    #expect(shortcut.canChangeShell(for: nil))
    shortcut.select(other.id, in: shells, for: nil)
    #expect(shells.selected === other)
}

@MainActor
@Test(arguments: [false, true])
func aFailedSSHLookupLeavesOpenShellsVisibleAndSelectable(chooseCurrentShell: Bool) async throws {
    let backend = TerminalFixture()
    let host = try #require(OCPty.SSHDestination(host: "studio-one"))
    backend.shells = [.init(id: "pty_first", destination: nil), .init(id: "pty_second", destination: nil)]
    let shells = OCTerminalShells(pty: backend)
    await shells.open()
    let current = try #require(shells.selected)
    let other = try #require(shells.sessions.first { $0 !== current })

    backend.failRunning = true
    let opened = await shells.open(matching: host)
    var shortcut = OCTerminal.Shortcut.failed

    #expect(opened == .failed)
    #expect(!shells.listFailed)
    #expect(shells.selected === current)
    #expect(shortcut.selected(in: shells) == nil)

    let chosen = chooseCurrentShell ? current : other
    shortcut.select(chosen.id, in: shells, for: host)
    #expect(shortcut.selected(in: shells) === chosen)
    #expect(backend.created == 0 && backend.removals == 0)
}

@MainActor
private func terminalWait(_ condition: @MainActor () async -> Bool) async throws {
    let clock = ContinuousClock()
    let timeout = clock.now + .seconds(3)
    while !(await condition()) {
        try #require(clock.now < timeout, "Terminal fixture timed out")
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private final class TerminalFixture: OCTerminalBackend, OCTerminalSocket {
    var shells: [OCPty.Shell] = []
    var failRunning = false
    var holdsRunning = false
    var onHeldInventory: (() -> Void)?
    var holdsCreate = false
    var createError: (any Error)?
    var holdsSend = false
    var holdsRemoval = false
    var failedRemovals = 0
    var holdsResize = false
    var holdsStatus = false
    var offline = false
    private(set) var destinations: [OCPty.SSHDestination?] = []
    private(set) var createTitle: String?
    private(set) var cursors: [Int?] = []
    private(set) var sent: [String] = []
    private(set) var resizeCount = 0
    private(set) var lookups = 0
    private(set) var removedIDs: [String] = []
    private(set) var statusReturned = false
    private var replayed = false
    private var runningReply: CheckedContinuation<[OCPty.Shell], Error>?
    private var createReply: CheckedContinuation<String, Error>?
    private var receiveReply: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    private var sendReply: CheckedContinuation<Void, Error>?
    private var resizeReply: CheckedContinuation<Void, Error>?
    private var statusReply: CheckedContinuation<OCPty.Status, Never>?
    private var removalReply: CheckedContinuation<Void, Never>?

    var created: Int { destinations.count }
    var removals: Int { removedIDs.count }
    var loadingRunning: Bool { runningReply != nil }
    var creating: Bool { createReply != nil }
    var receiving: Bool { receiveReply != nil }
    var sending: Bool { sendReply != nil }
    var resizing: Bool { resizeReply != nil }
    var checkingStatus: Bool { statusReply != nil }
    var removing: Bool { removalReply != nil }

    func running() async throws -> [OCPty.Shell] {
        if holdsRunning {
            return try await withCheckedThrowingContinuation {
                runningReply = $0
                onHeldInventory?()
            }
        }
        if failRunning { throw OCError("Fixture could not list shells") }
        return shells
    }

    func resolveRunning(_ result: [OCPty.Shell]) {
        let reply = runningReply
        runningReply = nil
        reply?.resume(returning: result)
    }

    func create(connectingTo destination: OCPty.SSHDestination?, title: String) async throws -> String {
        destinations.append(destination)
        createTitle = title
        if let createError { throw createError }
        if holdsCreate { return try await withCheckedThrowingContinuation { createReply = $0 } }
        return "pty_fixture"
    }

    func resolveCreate(_ id: String) {
        let reply = createReply
        createReply = nil
        reply?.resume(returning: id)
    }

    func failCreate(_ error: any Error = URLError(.networkConnectionLost)) {
        let reply = createReply
        createReply = nil
        reply?.resume(throwing: error)
    }

    func connect(_ id: String, after cursor: Int?) throws -> any OCTerminalSocket {
        cursors.append(cursor)
        replayed = false
        return self
    }

    func resume() {}

    func receive() async throws -> URLSessionWebSocketTask.Message {
        if offline { throw OCError("Fixture is offline") }
        if replayed { return try await withCheckedThrowingContinuation { receiveReply = $0 } }
        replayed = true
        return .data(Data([0]) + Data(#"{"cursor":17}"#.utf8))
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        if case .string(let text) = message { sent.append(text) }
        if holdsSend { try await withCheckedThrowingContinuation { sendReply = $0 } }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        failReceive()
        let reply = sendReply
        sendReply = nil
        reply?.resume(throwing: OCError("Fixture socket closed"))
    }

    func deliverOutput(_ text: String) {
        let reply = receiveReply
        receiveReply = nil
        reply?.resume(returning: .string(text))
    }

    func failReceive() {
        let reply = receiveReply
        receiveReply = nil
        reply?.resume(throwing: OCError("Fixture socket closed"))
    }

    func resize(_ id: String, to size: OCPty.Size) async throws {
        resizeCount += 1
        if holdsResize { try await withCheckedThrowingContinuation { resizeReply = $0 } }
    }

    func failResize() {
        let reply = resizeReply
        resizeReply = nil
        reply?.resume(throwing: OCError("Fixture PTY exited"))
    }

    func status(_ id: String) async throws -> OCPty.Status {
        lookups += 1
        if offline { throw OCError("Fixture is offline") }
        guard holdsStatus else { return .running }
        let status = await withCheckedContinuation { statusReply = $0 }
        statusReturned = true
        return status
    }

    func resolveStatus(_ status: OCPty.Status) {
        let reply = statusReply
        statusReply = nil
        reply?.resume(returning: status)
    }

    func remove(_ id: String) async throws {
        if failedRemovals > 0 {
            failedRemovals -= 1
            throw OCError("Fixture close did not confirm")
        }
        if holdsRemoval { await withCheckedContinuation { removalReply = $0 } }
        removedIDs.append(id)
        shells.removeAll { $0.id == id }
    }

    func resolveRemoval() {
        let reply = removalReply
        removalReply = nil
        reply?.resume()
    }
}

@MainActor @Test func aShellIsNamedAfterItsComputer() {
    #expect(OCTerminalShells.hostName("Studio.local", or: "10.0.0.2") == "Studio")
    #expect(OCTerminalShells.hostName("  build-1.example.com ", or: nil) == "build-1.example.com")
    #expect(OCTerminalShells.hostName("", or: "10.0.0.2") == "10.0.0.2")
    #expect(OCTerminalShells.hostName(nil, or: nil) == "OpenCode")
}
