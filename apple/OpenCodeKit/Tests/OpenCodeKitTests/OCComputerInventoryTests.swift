import Foundation
import Testing
@testable import OpenCodeKit

struct OCComputerInventoryTests {
    @Test func linkedComputersUseTheirReportedState() throws {
        let rows = try OCComputerMachine.rows(["data": [
            ["id": "studio", "status": ["type": "online", "os": "macos", "arch": "aarch64", "version": "0.3.2"]],
            ["id": "new", "status": ["type": "unpaired"]],
            ["id": "linux", "status": ["type": "offline"]],
            ["id": "old", "status": ["type": "incompatible", "reason": ["type": "protocol-error"]]],
        ]])
        #expect(rows.map(\.id) == ["linux", "new", "old", "studio"])
        #expect(rows.map(\.state) == [.offline, .unpaired, .incompatible, .online])
        #expect(rows.first?.version == nil)
        #expect(rows.last?.version == "0.3.2")
        #expect(rows.last?.platform == "macOS · aarch64")
        #expect(try OCComputerMachine.rows(["data": []]).isEmpty)
    }

    @Test func invalidMachineInventoryDoesNotLookEmpty() {
        #expect(throws: OCError.self) { try OCComputerMachine.rows([:]) }
        #expect(throws: OCError.self) {
            try OCComputerMachine.rows(["data": [
                ["id": "studio", "status": ["type": "online"]],
                ["id": "studio", "status": ["type": "offline"]],
            ]])
        }
    }

    @Test func machineStatusDistinguishesDisabledFeatureFromUnrelatedFailures() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCComputerMachineWire.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }

        let fixtures: [(String, MachineResult)] = [
            ("disabled", .unavailable),
            ("unsupported", .unavailable),
            ("forbidden", .failed),
            ("unauthenticated", .failed),
            ("unreachable", .failed),
            ("enabled", .available),
            ("cancelled", .interrupted)
        ]
        for (host, expected) in fixtures {
            let url = try #require(URL(string: "https://\(host).fixture.invalid"))
            let inventory = try OCComputerInventory(api: OCAPI(baseURL: url, token: "fixture-only", transport: transport))
            let actual: MachineResult = switch await inventory.machineStatus() {
            case .available(let rows): rows.isEmpty ? .available : .failed
            case .unavailable: .unavailable
            case .failed, .loading: .failed
            case nil: .interrupted
            }
            #expect(actual == expected, "Incorrect machine status for \(host)")
        }
    }

    @Test func cancelledComputerReadsDoNotPublishOrStartAnotherRequest() async {
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await OCComputerInventory.read {
                Issue.record("A cancelled computer read should not start a request.")
                return "fixture"
            }
        }.value
        #expect(cancelled == nil)

        let interrupted: OCInventoryResult<String>? = await OCComputerInventory.read { throw CancellationError() }
        #expect(interrupted == nil)
    }

    private enum MachineResult { case available, unavailable, failed, interrupted }

    @Test func shellJobsAreScopedAndUseNativeStatus() throws {
        let job: OCValue = ["id": "job_1", "sessionID": "ses_current", "kind": "shell", "status": "completed",
                            "command": "private arguments", "time": ["started": 1]]
        let newer: OCValue = ["id": "job_2", "sessionID": "ses_current", "kind": "shell", "status": "running",
                              "title": "Review output", "time": ["started": 2]]
        let jobs = try OCComputerJob.rows(["data": .array([job, newer])], sessionID: "ses_current")
        #expect(jobs.map(\.title) == ["Review output", "Shell command"])
        #expect(jobs.map(\.state) == [.running, .completed])
        #expect(throws: OCError.self) {
            try OCComputerJob.rows(["data": .array([job])], sessionID: "ses_other")
        }
    }
}

@Test func computerUsesOnlyTheUnambiguousSSHHostFromStockConfiguration() {
    let first: OCValue = ["info":["mcp":["servers":[
        "build": ["type":"local","command":["/usr/bin/ssh","-T","build-mac","run mcp --stdio"]],
        "laptop": ["type":"local","command":["ssh","--","dev.local","run","mcp"]],
        "multiple": ["type":"local","command":["ssh","build-mac","run mcp"]],
        "unsafe": ["type":"local","command":["ssh","-T","bad host","something"]],
        "options": ["type":"local","command":["ssh","-F","untrusted","studio","run"]],
        "disabled": ["type":"local","disabled":true,"command":["ssh","studio","run"]],
        "shell": ["type":"local","command":["sh","-c","ssh build-mac run"]],
        "remote": ["type":"remote","command":["ssh","ignore","run"]],
    ]]]]
    let override: OCValue = ["info":["mcp":["servers":["multiple":["type":"remote"]]]]]
    let destinations = OCComputerSSH.destinations(in: [first, override])
    #expect(destinations.mapValues(\.name) == ["build":"build-mac", "laptop":"dev.local"])
}

@Test func computerOnlyOffersSSHDestinationsFromConfirmedConfiguration() async {
    let original: OCValue = ["info":["mcp":["servers":[
        "build": ["type":"local","command":["ssh","old-studio","run"]],
    ]]]]
    let updated: OCValue = ["info":["mcp":["servers":[
        "build": ["type":"local","command":["ssh","new-studio","run"]],
    ]]]]
    #expect(OCComputerSSH.destinations(from: .available([original]))["build"]?.host == "old-studio")
    #expect(OCComputerSSH.destinations(from: .loading).isEmpty)
    let failed: OCInventoryResult<[OCValue]>? = await OCComputerInventory.read { throw URLError(.timedOut) }
    #expect(OCComputerSSH.destinations(from: failed).isEmpty)
    #expect(OCComputerSSH.destinations(from: nil).isEmpty)
    #expect(OCComputerSSH.destinations(from: .unavailable).isEmpty)
    #expect(OCComputerSSH.destinations(from: .available([updated]))["build"]?.host == "new-studio")
}

private final class OCComputerMachineWire: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, url.path == "/api/experimental/machine",
              request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body): (Int, String)
        switch host {
        case "disabled.fixture.invalid":
            (status, body) = (403, #"{"_tag":"ForbiddenError","message":"Machines are disabled; enable experimental.machines"}"#)
        case "unsupported.fixture.invalid": (status, body) = (404, "{}")
        case "forbidden.fixture.invalid": (status, body) = (403, #"{"_tag":"ForbiddenError","message":"Policy denied"}"#)
        case "unauthenticated.fixture.invalid": (status, body) = (401, "{}")
        case "unreachable.fixture.invalid": (status, body) = (503, "{}")
        case "enabled.fixture.invalid": (status, body) = (200, #"{"data":[]}"#)
        case "cancelled.fixture.invalid":
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
