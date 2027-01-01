import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("Server time zone", .serialized) @MainActor
struct OCServerTimeZoneTests {
    @Test func failedConfigSaveDoesNotUpdateProactiveTimeZone() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        let api = try TimeZoneWire.api()
        let files = OCSettingFiles(api: api, project: nil)
        await files.load()
        #expect(files.fields["timezone"] == "America/New_York")

        // Another device changes the config before this save runs, causing a 409 conflict.
        TimeZoneWire.state.withLock { $0.configBytes = Data(#"{"timezone":"Europe/Berlin"}"#.utf8) }
        let home = try OCSession(raw: TimeZoneWire.primarySession)
        let saved = files.set("timezone", to: .string("Asia/Tokyo"), home: home)

        #expect(await saved.value == false)
        #expect(files.timeZoneIssue == nil)
        #expect(files.saveIssue != nil)
        #expect(files.fields["timezone"] == "Europe/Berlin")
        #expect(TimeZoneWire.state.withLock { $0.proactiveUpdates }.isEmpty)
    }

    @Test func confirmedTimeZoneSaveUpdatesProactiveEvenWhenHomeIsNil() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        let api = try TimeZoneWire.api()
        let files = OCSettingFiles(api: api, project: nil)
        await files.load()

        let saved = files.set("timezone", to: .string("America/Los_Angeles"))
        #expect(await saved.value == true)
        #expect(files.timeZoneIssue == nil)
        #expect(files.saveIssue == nil)
        #expect(files.fields["timezone"] == "America/Los_Angeles")
        let updates = TimeZoneWire.state.withLock { $0.proactiveUpdates }
        #expect(updates.count == 1)
        #expect(updates.first?.directory == "/srv/everything")
        #expect(updates.first?.input["settings"]["timeZone"] == "America/Los_Angeles")
    }

    @Test(arguments: [200, 500])
    func timeZoneSaveWarnsOnlyWhenEverythingLookupFails(status: Int) async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        TimeZoneWire.state.withLock { $0.homePageStatus = status }
        let files = OCSettingFiles(api: try TimeZoneWire.api(), project: nil)
        await files.load()

        let saved = files.set("timezone", to: .string("Asia/Tokyo"))
        #expect(await saved.value)
        #expect(files.fields["timezone"] == "Asia/Tokyo")
        #expect(files.timeZoneIssue == (status == 200 ? nil : String(localized: "Proactive still uses its earlier time zone. Try again.")))
        #expect(TimeZoneWire.state.withLock { $0.proactiveUpdates }.isEmpty)
    }

    @Test func retryingSameTimeZoneStillSyncsProactiveAfterEarlierFailure() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#, failProactive: true)
        let api = try TimeZoneWire.api()
        let files = OCSettingFiles(api: api, project: nil)
        await files.load()
        let home = try OCSession(raw: TimeZoneWire.primarySession)
        let first = files.set("timezone", to: .string("Europe/London"), home: home)
        #expect(await first.value == true)
        #expect(files.timeZoneIssue != nil)
        #expect(files.fields["timezone"] == "Europe/London")

        TimeZoneWire.state.withLock { $0.failProactive = false }
        let retry = files.set("timezone", to: .string("Europe/London"), home: home)
        #expect(await retry.value == true)
        #expect(files.timeZoneIssue == nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Europe/London")
    }

    @Test func advancedTimeZoneSaveUpdatesProactiveAndReportsPartialFailure() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        let api = try TimeZoneWire.api()
        let files = OCSettingFiles(api: api, project: nil)
        await files.load()

        let first = try draft(in: files, zone: "Asia/Tokyo")
        #expect(await first.save())
        #expect(files.fields["timezone"] == "Asia/Tokyo")
        #expect(files.timeZoneIssue == nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Asia/Tokyo")

        TimeZoneWire.state.withLock { $0.failProactive = true }
        let second = try draft(in: files, zone: "Europe/Berlin")
        #expect(await second.save())
        #expect(files.fields["timezone"] == "Europe/Berlin")
        #expect(files.timeZoneIssue != nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Asia/Tokyo")

        let reset = try draft(in: files, zone: nil)
        #expect(await reset.save())
        #expect(files.fields["timezone"] == nil)
        #expect(files.timeZoneIssue != nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveUpdates.count } == 2)
    }

    @Test func textTimeZoneSaveUpdatesProactiveAndReportsPartialFailure() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        let files = OCSettingFiles(api: try TimeZoneWire.api(), project: nil, readsMain: false)
        await files.load()

        let first = try await saveTextZone("Asia/Tokyo", in: files)
        files.didSave(try #require(first.file), key: "timezone", issue: first.issue)
        #expect(files.fields["timezone"] == "Asia/Tokyo")
        #expect(files.timeZoneIssue == nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Asia/Tokyo")

        TimeZoneWire.state.withLock { $0.failProactive = true }
        let second = try await saveTextZone("Europe/Berlin", in: files)
        files.didSave(try #require(second.file), key: "timezone", issue: second.issue)
        #expect(files.fields["timezone"] == "Europe/Berlin")
        #expect(files.timeZoneIssue != nil)
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Asia/Tokyo")
    }

    @Test(.timeLimit(.minutes(1))) func timeZoneSavesStayBusyUntilProactiveFinishes() async throws {
        TimeZoneWire.reset(config: #"{"timezone":"America/New_York"}"#)
        let api = try TimeZoneWire.api()
        let files = OCSettingFiles(api: api, project: nil)
        let advanced = OCSettingFiles(api: try TimeZoneWire.api(), project: nil)
        await files.load()
        let home = try OCSession(raw: TimeZoneWire.primarySession)
        let (reads, began) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        TimeZoneWire.state.withLock {
            $0.pauseBackgroundRead = {
                began.yield(())
                _ = release.wait(timeout: .now() + 10)
            }
        }
        let first = files.set("timezone", to: .string("Asia/Tokyo"), home: home)
        var iterator = reads.makeAsyncIterator()
        _ = await iterator.next()
        defer { release.signal(); began.finish() }

        #expect(files.fields["timezone"] == "Asia/Tokyo")
        #expect(files.pending["timezone"] == "Asia/Tokyo")
        let overlapping = files.set("timezone", to: .string("Europe/Berlin"), home: home)
        #expect(await overlapping.value == false)
        let confirmed = try #require(files.file)
        try advanced.adopt(confirmed)
        let next = try draft(in: advanced, zone: "Europe/Berlin")
        #expect(await next.save() == false)
        #expect(next.issue != nil)
        let text = try await saveTextZone("Europe/Berlin", in: advanced)
        #expect(text.file == nil && text.issue == next.issue)
        #expect(TimeZoneWire.state.withLock { $0.configBytes } == confirmed.original)

        TimeZoneWire.state.withLock { $0.pauseBackgroundRead = nil }
        release.signal()
        #expect(await first.value)
        #expect(files.pending.isEmpty)
        #expect(await next.save())
        #expect(advanced.fields["timezone"] == "Europe/Berlin")
        #expect(TimeZoneWire.state.withLock { $0.proactiveSettings["timeZone"] } == "Europe/Berlin")
    }

    private func saveTextZone(_ zone: OCValue, in files: OCSettingFiles) async throws -> (file: OCFile?, issue: String?) {
        let selection = try #require(files.open("timezone"))
        let schema = try #require(OCSettingsSchema.bundled)
        let bytes = try #require(try selection.edit.updatedBytes(zone, schema: schema))
        return try await OCSettingEditPage.save(bytes, value: zone, edit: selection.edit, api: files.api, project: files.project)
    }

    private func draft(in files: OCSettingFiles, zone: String?) throws -> OCSettingDraft {
        let selection = try #require(files.open("timezone"))
        let schema = try #require(OCSettingsSchema.bundled)
        let draft = OCSettingDraft(api: files.api, project: nil, edit: selection.edit, main: nil, schema: schema) { saved, issue in
            files.didSave(saved, key: selection.edit.key, issue: issue)
        }
        draft.value = zone.map(OCValue.string)
        return draft
    }
}

private final class TimeZoneWire: URLProtocol {
    struct ProactiveUpdate: Equatable, Sendable {
        let directory: String
        let input: OCValue
    }

    static let primarySession: OCValue = [
        "id": "ses_home",
        "title": "Everything",
        "location": ["directory": "/srv/everything"],
        "metadata": ["unbound.sidebar": ["primary": true]],
    ]

    static let otherSession: OCValue = [
        "id": "ses_other",
        "title": "Notes",
        "location": ["directory": "/srv/notes"],
        "metadata": ["unbound.sidebar": ["primary": false]],
    ]

    static let defaultProactive: OCValue = [
        "enabled": true, "paused": false, "model": "openai/gpt-6.3-astra", "timeZone": "America/New_York",
        "briefOn": true, "briefTime": "08:00", "checksOn": true, "checkTimes": ["10:30", "12:30", "15:30"],
        "quietOn": true, "quietStart": "23:00", "quietEnd": "08:00",
    ]

    struct State: Sendable {
        var configBytes = Data("{}".utf8)
        var proactiveSettings = TimeZoneWire.defaultProactive
        var proactiveRevision = 1
        var failProactive = false
        var homePageStatus: Int?
        var pauseBackgroundRead: (@Sendable () -> Void)?
        var proactiveUpdates: [ProactiveUpdate] = []
    }

    static let state = Mutex(State())

    static func reset(config: String, failProactive: Bool = false) {
        state.withLock {
            $0 = State(configBytes: Data(config.utf8), failProactive: failProactive)
        }
    }

    static func api() throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TimeZoneWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://timezone.invalid")), token: "fixture",
                         transport: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } },
                               uniquingKeysWith: { _, latest in latest })
        let rawBody = body() ?? Data()

        if method == "GET", url.path == "/api/config" {
            let entries: OCValue = [["type": "document", "path": "/home/.config/opencode/opencode.jsonc"]]
            respondJSON(url, status: 200, body: entries)
            return
        }
        if method == "GET", url.path == "/api/fs/read/opencode.jsonc" {
            let bytes = Self.state.withLock { $0.configBytes }
            respondData(url, status: 200, bytes: bytes, contentType: "application/octet-stream")
            return
        }
        if method == "POST", url.path == "/api/experimental/fs/write" {
            Self.state.withLock { $0.configBytes = rawBody }
            respondJSON(url, status: 200, body: ["data": ["path": "opencode.jsonc"]])
            return
        }
        if method == "GET", url.path == "/api/session" {
            let cursor = query["cursor"]
            if cursor == nil {
                respondJSON(url, status: 200, body: ["data": [Self.otherSession], "cursor": ["next": "p2"]])
            } else if cursor == "p2" {
                if let status = Self.state.withLock({ $0.homePageStatus }) {
                    respondJSON(url, status: status, body: ["data": [], "cursor": [:]])
                } else {
                    respondJSON(url, status: 200, body: ["data": [Self.primarySession], "cursor": [:]])
                }
            } else {
                respondJSON(url, status: 200, body: ["data": [], "cursor": [:]])
            }
            return
        }
        if method == "POST", url.lastPathComponent == "getBackground" {
            Self.state.withLock { $0.pauseBackgroundRead }?()
            let reply: OCValue = Self.state.withLock { state in
                ["output": ["revision": .number(Decimal(state.proactiveRevision)),
                            "settings": state.proactiveSettings, "lastRun": [:], "quietNow": false]]
            }
            respondJSON(url, status: 200, body: reply)
            return
        }
        if method == "POST", url.lastPathComponent == "updateBackground" {
            let input = (try? JSONDecoder().decode(OCValue.self, from: rawBody))?["input"] ?? .null
            let directory = query["location[directory]"] ?? ""
            let reply: OCValue = Self.state.withLock { state in
                state.proactiveUpdates.append(ProactiveUpdate(directory: directory, input: input))
                if state.failProactive {
                    return ["output": ["ok": false, "error": "settings_conflict"]]
                }
                for (key, value) in input["settings"].object { state.proactiveSettings[key] = value }
                state.proactiveRevision += 1
                return ["output": ["ok": true, "revision": .number(Decimal(state.proactiveRevision)),
                                   "settings": state.proactiveSettings]]
            }
            respondJSON(url, status: 200, body: reply)
            return
        }
        respondJSON(url, status: 404, body: [:])
    }

    private func respondJSON(_ url: URL, status: Int, body: OCValue) {
        let bytes = (try? JSONEncoder().encode(body)) ?? Data()
        respondData(url, status: status, bytes: bytes, contentType: "application/json")
    }

    private func respondData(_ url: URL, status: Int, bytes: Data, contentType: String) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": contentType]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        guard let stream = request.httpBodyStream else { return request.httpBody }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return count < 0 ? nil : data }
            data.append(buffer, count: count)
        }
    }
}
