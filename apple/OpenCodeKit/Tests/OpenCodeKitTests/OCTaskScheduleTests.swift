import Foundation
import Testing
@testable import OpenCodeKit

struct OCTaskScheduleTests {
    @Test @MainActor func emptyTaskSearchRequiresASuccessfulCurrentScheduleRead() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://schedules.invalid")), token: "fixture-token")
        let workspace = OCWorkspace(api: api, profile: "schedule-fixture-" + UUID().uuidString)
        defer { workspace.deactivate() }
        let read = try #require(OCProjectWork.ScheduleRead(workspace: workspace, enabled: true))
        typealias Load = OCProjectWork.ScheduleLoad

        #expect(!Load.loading.isLoaded(for: read))
        #expect(!Load.failed.isLoaded(for: read))
        let loaded = Load.loaded(read)
        #expect(loaded.isLoaded(for: read))
        #expect(!loaded.isLoaded(for: nil))

        workspace.reloadTaskSchedules()
        let refresh = try #require(OCProjectWork.ScheduleRead(workspace: workspace, enabled: true))
        #expect(!loaded.isLoaded(for: refresh))
    }

    @Test func loadsAllVisibleSchedulesFromOneUnfilteredNativeList() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScheduleListProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://schedules.invalid")),
                            token: "fixture-token", transport: transport)
        let schedules = try await OCScheduleItem.read(api)
        #expect(schedules.map(\.id) == ["aut_one", "aut_two", "aut_detached"])
        #expect(schedules.map(\.sessionID) == ["ses_one", "ses_two", nil])
    }

    @Test func doesNotTreatAPartialScheduleReplyAsACompleteList() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScheduleListProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://partial-schedules.invalid")),
                            token: "fixture-token", transport: transport)
        await #expect(throws: OCError.self) { try await OCScheduleItem.read(api) }
    }

    @Test func filtersRootAndDescendantSchedulesByOwningChannelAndSearch() throws {
        let research = try session("ses_research", title: "Research")
        let design = try session("ses_design", title: "Design")
        let child = try session("ses_child", title: "Fact check", parentID: research.id)
        let nested = try session("ses_nested", title: "Sources", parentID: child.id)
        let archived = try session("ses_archived", title: "Archived", archived: true)
        let orphan = try session("ses_orphan", title: "Orphan", parentID: "ses_deleted")
        let directory = OCTaskDirectory(sessions: [research, design, child, nested, archived, orphan], active: [])
        let schedules = try [
            schedule("aut_morning", owner: research.id, name: "Morning review"),
            schedule("aut_sources", owner: nested.id, name: "Check citations", status: "paused"),
            schedule("aut_design", owner: design.id, name: "Prepare mockups", status: "done"),
            schedule("aut_archived", owner: archived.id, name: "Stale"),
            schedule("aut_orphan", owner: orphan.id, name: "Unlinked"),
            schedule("aut_detached", owner: nil, name: "Detached")
        ]

        let aggregate = OCTaskSchedule.rows(schedules, in: directory, channelID: nil, search: "")
        #expect(aggregate.map(\.id) == ["aut_morning", "aut_sources", "aut_design"])
        #expect(aggregate.map(\.channel.id) == [research.id, research.id, design.id])
        #expect(aggregate.map(\.session.id) == [research.id, nested.id, design.id])

        let scoped = OCTaskSchedule.rows(schedules, in: directory, channelID: research.id, search: "")
        #expect(scoped.map(\.id) == ["aut_morning", "aut_sources"])
        let search = OCTaskSchedule.rows(schedules, in: directory, channelID: research.id, search: "  cItAtIoNs  ")
        #expect(search.map(\.id) == ["aut_sources"])
        let other = OCTaskSchedule.rows(schedules, in: directory, channelID: design.id, search: "research")
        #expect(other.isEmpty)
    }

    private func session(_ id: String, title: String, parentID: String? = nil, archived: Bool = false) throws -> OCSession {
        var raw: OCValue = ["id": .string(id), "title": .string(title)]
        if let parentID { raw["parentID"] = .string(parentID) }
        if archived { raw["time"] = ["archived": 1_790_000_000_000] }
        return try OCSession(raw: raw)
    }

    private func schedule(_ id: String, owner: String?, name: String, status: String = "active") throws -> OCScheduleItem {
        var raw: OCValue = ["id": .string(id), "name": .string(name), "status": .string(status),
                            "trigger": ["type": "every", "every": "1 day"]]
        if let owner { raw["sessionID"] = .string(owner) }
        return try OCScheduleItem(raw)
    }
}

private final class ScheduleListProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "GET", url.path == "/api/experimental/automation",
              url.query == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var headers = ["Content-Type": "application/json"]
        if url.host == "partial-schedules.invalid" { headers["Content-Range"] = "rows 0-2/4" }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = """
        {"data":[
          {"id":"aut_one","sessionID":"ses_one","name":"First schedule","status":"active"},
          {"id":"aut_two","sessionID":"ses_two","name":"Second schedule","status":"paused"},
          {"id":"aut_detached","name":"Detached schedule","status":"done"}
        ]}
        """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
