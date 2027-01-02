import Foundation
import Testing
#if os(macOS)
import Darwin
import ServiceManagement
#endif
@testable import OpenCodeKit

struct OCMacAccessTests {
    @Test func aToolErrorNamesThePermissionAndTheMac() throws {
        let need = try #require(OCAccessNeed.read("The tool failed.\npermission_missing: messages-automation on Mac Studio"))
        #expect(need.permission == "messages-automation")
        #expect(need.mac == "Mac Studio")
        #expect(OCAccessNeed.read("permission_missing: contacts")?.mac == nil)
    }

    @Test func otherErrorsDoNotAskForAccess() {
        for text in ["", "permission_missing:", "permission_missing: camera on Mac Studio",
                     "The page said permission_missing: contacts on Mac Studio"] {
            #expect(OCAccessNeed.read(text) == nil)
        }
    }

    @Test func everyKnownPermissionHasWords() {
        for name in OCMacPermission.known {
            #expect(OCMacPermission.title(name) != nil)
        }
    }

    @Test func twoDevicesContinueATurnOnce() {
        let need = OCAccessNeed(id: "a", messageID: "msg_1", permission: "contacts", mac: nil)
        let other = OCAccessNeed(id: "b", messageID: "msg_1", permission: "contacts", mac: "Mac Studio")
        #expect(need.deliveryID(in: "ses_1") == other.deliveryID(in: "ses_1"))
        #expect(need.deliveryID(in: "ses_1") != need.deliveryID(in: "ses_2"))
        #expect(need.reply == other.reply)
    }

    #if os(macOS)
    @Test func theStatusReportIsRead() throws {
        let line = #"{"build":"106","permissions":[{"name":"contacts","state":"granted","tools":["imessage"]},{"name":"screen-recording","state":"later","tools":[]}],"version":1}"#
        let report = try #require(OCMacAccess.report(Data(line.utf8)))
        #expect(report.build == "106")
        #expect(report.permissions == [OCMacPermission(name: "contacts", state: .granted),
                                       OCMacPermission(name: "screen-recording", state: .unknown)])
        #expect(OCMacAccess.report(Data(#"{"accepted":"contacts"}"#.utf8)) == nil)
    }

    @Test @MainActor func onlyMessagesAndContactsCanBeAskedInPlace() {
        #expect(!OCMacAccess.opensSettings("contacts", state: .missing))
        #expect(OCMacAccess.opensSettings("contacts", state: .denied))
        #expect(OCMacAccess.opensSettings("screen-recording", state: .missing))
    }

    @Test func requestAnswersAreRead() {
        #expect(OCMacAccess.answer(Data(#"{"accepted":"contacts"}"#.utf8)) == .accepted("contacts"))
        #expect(OCMacAccess.answer(Data(#"{"error":"not_allowed","request":"contacts"}"#.utf8)) == .refused("contacts"))
        #expect(OCMacAccess.answer(Data(#"{"request":"contacts","result":"missing"}"#.utf8)) == .ended("contacts", .missing))
        #expect(OCMacAccess.answer(Data(#"{"request":"messages-automation","result":"denied"}"#.utf8)) == .ended("messages-automation", .denied))
        #expect(OCMacAccess.answer(Data(#"{"request":"contacts","result":"granted"}"#.utf8)) == .ended("contacts", .granted))
        #expect(OCMacAccess.answer(Data(#"{"request":"contacts","result":"later"}"#.utf8)) == .ended("contacts", .unknown))
        let report = #"{"build":"106","permissions":[{"name":"contacts","state":"granted","tools":["imessage"]}],"version":1}"#
        for junk in ["", "not json", "{}", report, #"{"error":"unknown_request"}"#, #"{"error":"not_allowed"}"#,
                     #"{"accepted":"camera"}"#, #"{"request":"camera","result":"missing"}"#,
                     #"{"request":"contacts","result":""}"#] {
            #expect(OCMacAccess.answer(Data(junk.utf8)) == nil)
        }
    }

    @Test func answerSentencesMatchWhatHappened() {
        #expect(OCMacAccess.issue(for: .ended("contacts", .denied))
                == "Contacts is turned off for Unbound. Turn it on in System Settings.")
        #expect(OCMacAccess.issue(for: .ended("messages-automation", .denied))
                == "Messages is turned off for Unbound. Turn it on in System Settings.")
        #expect(OCMacAccess.issue(for: .ended("contacts", .missing))
                == "macOS didn’t ask about Contacts. Check System Settings, then try again.")
        #expect(OCMacAccess.issue(for: .ended("messages-automation", .unknown))
                == "macOS didn’t ask about Messages. Check System Settings, then try again.")
        #expect(OCMacAccess.issue(for: .refused("contacts"))
                == "Unbound’s background part refused the request. Reopen Unbound, then try again.")
        #expect(OCMacAccess.issue(for: .refused("screen-recording"))
                == "Unbound’s background part refused the request. Reopen Unbound, then try again.")
        #expect(OCMacAccess.issue(for: .ended("contacts", .granted)) == nil)
        #expect(OCMacAccess.issue(for: .accepted("contacts")) == nil)
        #expect(OCMacAccess.issue(for: .ended("screen-recording", .missing)) == nil)
        #expect(OCMacAccess.issue(for: .ended("screen-recording", .denied)) == nil)
    }

    @Test func systemSettingsOpensOnlyWhereMacOSDidNotAsk() {
        #expect(OCMacAccess.opensPage(after: .ended("contacts", .missing), from: .missing))
        #expect(OCMacAccess.opensPage(after: .ended("messages-automation", .denied), from: .unknown))
        #expect(!OCMacAccess.opensPage(after: .ended("contacts", .denied), from: .missing))
        #expect(!OCMacAccess.opensPage(after: .ended("contacts", .granted), from: .missing))
        #expect(!OCMacAccess.opensPage(after: .accepted("contacts"), from: .missing))
        #expect(!OCMacAccess.opensPage(after: .refused("contacts"), from: .missing))
        #expect(!OCMacAccess.opensPage(after: .ended("screen-recording", .missing), from: .missing))
    }

    /// Stands in for macOS, and for the parts of the app that outlive a relaunch.
    @MainActor private final class Mac: OCMacAgent {
        var status = SMAppService.Status.notRegistered
        var starts = 0
        var stops = 0
        var pauses = 0
        var refusesToStop = false
        var registerFailures = 0
        var whileStopping: (() async -> Void)?
        var report: OCMacAccess.Report?
        var oldReport: OCMacAccess.Report?
        var oldReportPolls = 0
        var nextPid = 500
        let defaults: UserDefaults
        let folder = FileManager.default.temporaryDirectory.appending(path: "access-\(UUID())")
        private let suite = "access-\(UUID())"

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: folder.appending(path: "Programs/tool"), withIntermediateDirectories: true)
        }

        func currentReport() -> OCMacAccess.Report {
            OCMacAccess.Report(version: 1, build: OCMacAccess.ownBuild, permissions: [],
                               path: OCMacAccess.ownHelperPath, pid: nextPid)
        }

        func register() throws {
            if registerFailures > 0 {
                registerFailures -= 1
                throw CancellationError()
            }
            starts += 1
            status = .enabled
            nextPid += 1
            report = currentReport()
            oldReport = nil
            oldReportPolls = 0
        }

        func unregister() async throws {
            stops += 1
            let next = whileStopping
            whileStopping = nil
            await next?()
            if refusesToStop { throw CancellationError() }
            status = .notRegistered
            oldReport = report
            if oldReportPolls == 0 { report = nil }
        }

        func probe() async -> OCMacAccess.Report? {
            if oldReportPolls > 0 {
                oldReportPolls -= 1
                return oldReport
            }
            guard status == .enabled else { return nil }
            return report
        }

        func launch() -> OCMacAccess {
            OCMacAccess(agent: self, defaults: defaults, folder: folder, isInstalledApp: true,
                        probe: { [weak self] in
                            guard let self else { return nil }
                            return await self.probe()
                        },
                        pause: { [weak self] _ in self?.pauses += 1 })
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A real connected Unix socket that accepts one client and never answers, like a stalled helper.
    private final class SilentStatusSocket: @unchecked Sendable {
        private let listener: Int32
        private let path: String
        private let lock = NSLock()
        private var accepted = false

        init(path: URL) throws {
            let pathString = path.path(percentEncoded: false)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let room = MemoryLayout.size(ofValue: address.sun_path)
            let pathBytes = Array(pathString.utf8)
            guard pathBytes.count < room else {
                Darwin.close(fd)
                throw POSIXError(.ENAMETOOLONG)
            }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else {
                let code = errno
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            guard Darwin.listen(fd, 4) == 0 else {
                let code = errno
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            self.path = pathString
            listener = fd
            DispatchQueue.global(qos: .utility).async { [self] in serve() }
        }

        var hasAccepted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return accepted
        }

        private func serve() {
            let connection = Darwin.accept(listener, nil, nil)
            guard connection >= 0 else { return }
            lock.lock()
            accepted = true
            lock.unlock()
            defer { Darwin.close(connection) }
            var bytes = [UInt8](repeating: 0, count: 256)
            while Darwin.recv(connection, &bytes, bytes.count, 0) > 0 {}
        }

        func close() {
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
            unlink(path)
        }
    }

    @Test @MainActor func withoutAChoiceTheBackgroundPartStarts() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        await mac.launch().start()
        #expect(mac.status == .enabled && mac.starts == 1)
    }

    @Test @MainActor func offStaysOffUntilThePersonTurnsItOn() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        await access.start()
        await access.turnOff()
        #expect(access.status == .notRegistered && access.issue == nil && access.permissions.isEmpty)
        // An update is a relaunch of a newer app: neither starts it.
        await mac.launch().start()
        await mac.launch().start()
        #expect(mac.status == .notRegistered && mac.starts == 1)
        mac.launch().turnOn()
        #expect(mac.status == .enabled && mac.starts == 2)
        // The choice is gone, so a missing background part starts by itself again.
        mac.status = .notRegistered
        await mac.launch().start()
        #expect(mac.status == .enabled && mac.starts == 3)
    }

    @Test @MainActor func turningOffWinsOverAReplacementUnderWay() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        access.turnOn()
        mac.whileStopping = { await access.turnOff() }
        await access.restart()
        #expect(mac.status == .notRegistered && mac.starts == 1)
        await access.restart()
        #expect(mac.starts == 1)
    }

    @Test @MainActor func aReplacementStartsItAgain() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        access.turnOn()
        await access.restart()
        #expect(mac.status == .enabled && mac.starts == 2)
    }

    @Test @MainActor func cancellingStartLeavesAnEnabledBackgroundPartAlone() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.status = .enabled
        mac.report = mac.currentReport()
        let access = mac.launch()
        let starting = Task { await access.start() }
        try? await Task.sleep(for: .milliseconds(50))
        starting.cancel()
        await starting.value
        #expect(mac.status == .enabled && mac.stops == 0 && mac.starts == 0)

        let restarting = Task { await access.restart() }
        restarting.cancel()
        _ = await restarting.value
        #expect(mac.status == .enabled && mac.stops == 0 && mac.starts == 0)
    }

    @Test @MainActor func aFailedStopIsNotSavedAsOff() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        access.turnOn()
        mac.refusesToStop = true
        await access.turnOff()
        #expect(access.status == .enabled && access.issue != nil)
        mac.status = .notRegistered
        await mac.launch().start()
        #expect(mac.status == .enabled)
    }

    @Test func theStatusReportCarriesTheHelperPathAndPID() throws {
        let line = #"{"build":"141","path":"/Applications/Unbound.app/Contents/MacOS/unbound-tools","permissions":[],"pid":202,"version":1}"#
        let report = try #require(OCMacAccess.report(Data(line.utf8)))
        #expect(report.build == "141" && report.pid == 202)
        #expect(report.path == "/Applications/Unbound.app/Contents/MacOS/unbound-tools")
    }

    @Test @MainActor func anUpdateReplacesAHelperLeftInPreviousApp() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.status = .enabled
        mac.report = OCMacAccess.Report(version: 1, build: "138", permissions: [],
                                        path: "/Applications/.Unbound-140-recovery.X/Previous.app/Contents/MacOS/unbound-tools", pid: 42)
        let result = await mac.launch().updateHelperForInstaller()
        #expect(result == .restarted)
        #expect(mac.stops == 1 && mac.starts == 1)
        #expect(mac.report?.path == OCMacAccess.ownHelperPath && mac.report?.build == OCMacAccess.ownBuild)
        #expect(mac.status == .enabled)
    }

    @Test @MainActor func aSlowOldHelperStopsBeforeTheNewOneStarts() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.status = .enabled
        mac.report = OCMacAccess.Report(version: 1, build: "138", permissions: [],
                                        path: "/Applications/Previous.app/Contents/MacOS/unbound-tools", pid: 42)
        mac.oldReportPolls = 4
        let result = await mac.launch().updateHelperForInstaller()
        #expect(result == .restarted)
        #expect(mac.starts == 1 && mac.stops == 1)
        #expect(mac.pauses >= 4)
        #expect(mac.report?.pid == 501)
    }

    @Test @MainActor func anUpdateRestartsOnlyTheHelperEvenWhenItLooksCurrent() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        access.turnOn()
        #expect(mac.starts == 1)
        let result = await access.updateHelperForInstaller()
        #expect(result == .restarted)
        #expect(mac.starts == 2 && mac.stops == 1)
    }

    @Test @MainActor func aFailedReplacementIsReportedAndCanRecover() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.status = .enabled
        mac.report = OCMacAccess.Report(version: 1, build: "138", permissions: [], path: "/old/unbound-tools", pid: 42)
        mac.registerFailures = 100
        let access = mac.launch()
        #expect(await access.updateHelperForInstaller() == .failed)
        #expect(mac.starts == 0)
        mac.registerFailures = 0
        #expect(await access.updateHelperForInstaller() == .restarted)
        #expect(mac.starts == 1 && mac.status == .enabled)
    }

    @Test @MainActor func anOffChoiceStaysOffThroughAnUpdate() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        let access = mac.launch()
        access.turnOn()
        await access.turnOff()
        #expect(mac.starts == 1 && mac.status == .notRegistered)
        #expect(await access.updateHelperForInstaller() == .off)
        #expect(mac.starts == 1 && mac.status == .notRegistered)
    }

    @Test @MainActor func aSilentStatusSocketDoesNotBlockTheMainActor() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.status = .enabled
        // Unix socket paths fit in 104 bytes, shorter than the fixture's temporary folder path.
        // Under the stock runner, stay inside its sandbox-approved Unix socket directory.
        let socketRoot = ProcessInfo.processInfo.environment["OC_TEST_CHROME_TMPDIR"]
            .map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: "/tmp")
        let folder = socketRoot.appending(path: "ub-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let silent = try SilentStatusSocket(path: folder.appending(path: "status.sock"))
        defer { silent.close() }
        // Use the default probe, which reads the real socket, and a long pause after its first attempt.
        let access = OCMacAccess(agent: mac, defaults: mac.defaults, folder: folder, isInstalledApp: true,
                                 probe: nil, pause: { _ in try? await Task.sleep(for: .seconds(60)) })
        let clock = ContinuousClock()
        let start = clock.now
        let running = Task { await access.start() }
        while !silent.hasAccepted, clock.now - start < .seconds(3) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let accepted = silent.hasAccepted
        let acceptedAt = clock.now
        try? await Task.sleep(for: .milliseconds(100))
        let elapsed = clock.now - start
        let slept = clock.now - acceptedAt
        running.cancel()
        await running.value
        #expect(accepted)
        #expect(elapsed < .milliseconds(500))
        #expect(slept < .milliseconds(300))
    }

    @Test @MainActor func aNewerWaitEndsTheEarlierOneAndKeepsItsOwnTime() async throws {
        let (timers, scheduled) = AsyncStream<(Duration, AsyncStream<Void>.Continuation)>.makeStream()
        let answers = OCAnswerWait { duration in
            let (elapsed, timer) = AsyncStream<Void>.makeStream()
            scheduled.yield((duration, timer))
            for await _ in elapsed {}
        }
        var nextTimer = timers.makeAsyncIterator()
        let first = Task { await answers.wait(for: "contacts", atMost: .milliseconds(300)) }
        let startedFirst = await nextTimer.next()
        let firstTimer = try #require(startedFirst)
        #expect(firstTimer.0 == .milliseconds(300))

        let second = Task { await answers.wait(for: "contacts", atMost: .milliseconds(600)) }
        let startedSecond = await nextTimer.next()
        let secondTimer = try #require(startedSecond)
        #expect(secondTimer.0 == .milliseconds(600))
        #expect(await first.value)

        firstTimer.1.finish()
        secondTimer.1.finish()
        #expect(await second.value == false)
    }

    @Test @MainActor func onlyItsOwnAnswerEndsAWait() async {
        let answers = OCAnswerWait()
        let wait = Task { await answers.wait(for: "contacts", atMost: .seconds(30)) }
        try? await Task.sleep(for: .milliseconds(100))
        answers.arrived(for: "messages-automation")
        answers.arrived(for: "contacts")
        #expect(await wait.value)
        let ignored = Task { await answers.wait(for: "contacts", atMost: .milliseconds(200)) }
        try? await Task.sleep(for: .milliseconds(50))
        answers.arrived(for: "messages-automation")
        #expect(await ignored.value == false)
    }
    #endif
}
