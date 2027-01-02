import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct PairingAndRequestTests {
    @Test @MainActor func aFailedSwitchCanWakeAnAlertWithoutAnObservedLoadingFrame() async throws {
        let server = OCServerSelection(loadToken: { _ in nil }, defaults: nil)
        let target = try #require(URL(string: "https://fixture.invalid"))
        let before = server.connectionEnds
        #expect(!server.loading)
        let connected = await server.connect(target)
        #expect(!connected)
        #expect(!server.loading)
        #expect(server.connectionEnds == before + 1)
    }
    @Test func appHandoffRequiresAnExactPairingLink() throws {
        let raw = "https://opencode.example:8443/auth/connect/once_1"
        let source = try OCPairing(link:raw)
        let link = try #require(source.appLink)
        #expect(OCPairing.invitationLink(from:link) == source)
        #expect(try OCPairing.pasted(" \(link.absoluteString)\n") == source)
        #expect(try OCPairing.pasted(raw) == source)
        #expect(throws: OCError.self) { try OCPairing.pasted("unbound://pair#\(link.absoluteString)") }
        #expect(link.path.isEmpty && link.query == nil)
        let invalid = ["unbound://other#https://opencode.example/auth/connect/test",
                       "unbound://pair/not-a-link#https://opencode.example/auth/connect/test",
                       "unbound://pair#https://opencode.example/auth/connect/test?extra=1",
                       "unbound://pair#https://opencode.example/"]
        for value in invalid {
            #expect(OCPairing.invitationLink(from:try #require(URL(string:value))) == nil)
        }
    }

    @Test func validPairingLinksAndSharedOrigin() throws {
        let connect = try OCPairing(link: "  https://opencode.example:8443/auth/connect/aB_0-9 \n")
        let slashHash = try OCPairing(link: "https://opencode.example:8443/#pair=aB_0-9")
        let bareHash = try OCPairing(link: "https://opencode.example:8443#pair=aB_0-9")
        #expect(connect == slashHash && slashHash == bareHash)
        #expect(connect.server.absoluteString == "https://opencode.example:8443")
        #expect(connect.code == "aB_0-9")
        let local = try OCPairing(link: "http://localhost:4096/#pair=local_1")
        let ipv4 = try OCPairing(link: "http://127.0.0.1:4096/auth/connect/dev-2")
        #expect(local.server.absoluteString == "http://localhost:4096")
        #expect(ipv4.server.absoluteString == "http://127.0.0.1:4096")
        let maxCode = String(repeating: "A", count: 128)
        let bounded = try OCPairing(link: "https://opencode.example/#pair=\(maxCode)")
        #expect(bounded.code == maxCode)
    }

    @Test @MainActor func forgettingWarnsForWaitingAndInUseDictationOnThatServer() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = "https://opencode.example"
        #expect(!OCKeptRecording.hasRecordings(profile: profile, in: folder))
        let recording = try #require(OCKeptRecording.create(for: .init(profile: profile, sessionID: "ses_chat"), in: folder))
        defer { recording.remove() }
        let writer = try #require(recording.writer())
        writer.append(Data([1, 2]))
        writer.close()

        #expect(OCKeptRecording.hasRecordings(profile: profile, in: folder))
        #expect(!OCKeptRecording.hasRecordings(profile: "https://other.example", in: folder))
        recording.letGo()
        #expect(OCKeptRecording.hasRecordings(profile: profile, in: folder))
    }

    @Test(arguments: [
        "", "   ", "http://opencode.example/auth/connect/abc123", "http://opencode.example/#pair=abc123",
        "ftp://opencode.example/#pair=abc123", "https://user:pass@opencode.example/#pair=abc123",
        "https://opencode.example/auth/connect/abc123?x=1", "https://opencode.example/?x=1#pair=abc123",
        "https://opencode.example/auth/connect/abc123#pair=abc123", "https://opencode.example/other/#pair=abc123",
        "https://opencode.example/#token=abc123", "https://opencode.example/#pair=",
        "https://opencode.example/auth/connect/", "https://opencode.example/auth/connect/a/b",
        "https://opencode.example/#pair=bad.code", "https://opencode.example/#pair=" + String(repeating: "a", count: 129)
    ])
    func rejectsInvalidPairingLinks(_ link: String) {
        #expect(throws: OCError.self) { _ = try OCPairing(link: link) }
        #expect(OCPairScanValidation.pairingURL(from: link) == nil)
        #if os(iOS)
        #expect(OCPairScanner.validatedPairingURL(from: link) == nil)
        #endif
    }

    @Test func scannerValidationNormalizesValidPairingLinksAndRejectsExtraParts() throws {
        let upper = try #require(OCPairScanValidation.pairingURL(from: "  HTTPS://opencode.example:8443/auth/connect/aB_0-9 \n"))
        #expect(upper == "https://opencode.example:8443/auth/connect/aB_0-9")
        #expect(try OCPairing(link: upper).code == "aB_0-9")
        #expect(OCPairScanValidation.pairingURL(from: "https://opencode.example/#pair=aB_0-9") == "https://opencode.example/#pair=aB_0-9")
        #expect(OCPairScanValidation.pairingURL(from: "https://opencode.example/docs#pair=foo") == nil)
        #expect(OCPairScanValidation.pairingURL(from: "https://opencode.example/auth/connect/a.b?x=1") == nil)
        #expect(OCPairScanValidation.pairingURL(from: "https://opencode.example/auth/connect/" + String(repeating: "a", count: 129)) == nil)
        #if os(iOS)
        #expect(OCPairScanner.validatedPairingURL(from: "HTTPS://opencode.example/auth/connect/aB_0-9") == "https://opencode.example/auth/connect/aB_0-9")
        #expect(OCPairScanner.validatedPairingURL(from: "https://opencode.example/docs#pair=foo") == nil)
        #endif
    }

    @Test func validatesOriginsAndTokens() throws {
        for raw in ["https://opencode.example", "https://opencode.example:8443/", "http://localhost:4096", "http://127.0.0.1:4096/"] {
            let url = try #require(URL(string: raw))
            #expect(OCAPI.valid(url))
        }
        for raw in ["http://opencode.example", "ftp://opencode.example", "https://opencode.example/api",
                    "https://opencode.example/?a=1", "https://opencode.example/#pair=a", "https://user@opencode.example"] {
            let url = try #require(URL(string: raw))
            #expect(!OCAPI.valid(url))
            #expect(throws: OCError.self) { _ = try OCAPI(baseURL: url, token: "valid-token") }
        }
        let base = try #require(URL(string: "https://opencode.example"))
        for token in ["", "tok\nen", "tok\0en", String(repeating: "x", count: 4097)] {
            #expect(throws: OCError.self) { _ = try OCAPI(baseURL: base, token: token) }
        }
    }

    @Test func pairingHasAOneMinuteLimitPerRequest() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture")
        let pairing = OCAPI.pairingSession(using: api.transport)
        defer { pairing.finishTasksAndInvalidate() }
        #expect(pairing.configuration.timeoutIntervalForResource == 60)
        #expect(pairing.configuration.timeoutIntervalForRequest == 40)
        #expect(pairing.delegate is OCSessionDelegate)
        #expect(api.transport.configuration.timeoutIntervalForResource > 60)
    }

    @Test func buildsAuthorizedRequestsForSharedOrigin() throws {
        let pairing = try OCPairing(link: "https://opencode.example:8443/#pair=code_1")
        let api = try OCAPI(baseURL: pairing.server, token: "secret-token")
        let query = OCAPI.location("/tmp/a b").merging(["z": "1&2"]) { _, rhs in rhs }
        let req = try api.request("/api/session", query: query)
        #expect(req.url?.absoluteString == "https://opencode.example:8443/api/session?location%5Bdirectory%5D=%2Ftmp%2Fa%20b&z=1%262")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("opencode:secret-token".utf8).base64EncodedString())
        let connect = try api.request("/auth/connect/" + OCAPI.segment("code_1"))
        #expect(connect.url?.absoluteString == "https://opencode.example:8443/auth/connect/code_1")
    }

    @Test(arguments: [
        "/other/path", "api/session", "//evil.example/api/session", "/api/session?x=1", "/api/session#frag",
        "/api/a\\b", "/api/a\nb", "/api/../secret", "/api/./session", "/api/%2e%2e/secret", "/api/%ZZ"
    ])
    func rejectsInvalidRequestPaths(_ path: String) throws {
        let base = try #require(URL(string: "https://opencode.example:8443"))
        let api = try OCAPI(baseURL: base, token: "secret-token")
        #expect(throws: OCError.self) { _ = try api.request(path) }
    }
}

@Test @MainActor func pairingPreviewSurvivesSettingsAndConnectionsDismissal() throws {
    let app = OpenCodeApplication()
    let api = try OCAPI(baseURL: #require(URL(string: "https://opencode.example")), token: "fixture")
    app.synchronizeWorkspace(api: api, profile: "fixture", restoredScope: api.scopeID)
    for page in [OCPanel.settings,.connections,.channel] {
        app.present(page)
        app.reviewPairing(try OCPairingReview("https://opencode.example/#pair=earlier"))
        #expect(app.sheet == nil)
        #expect(app.link == nil)
        app.reviewPairing(try OCPairingReview("https://opencode.example/#pair=current"))
        app.panelClosed()
        #expect(app.link?.code == "current")
        app.dismissPanel()
        app.panelClosed()
        #expect(app.link == nil)
    }
}

@Test @MainActor func discardedPairingStaysGoneWhenTheWindowReopens() throws {
    let app = OpenCodeApplication()
    let review = try OCPairingReview("https://opencode.example/#pair=once")
    app.reviewPairing(review)
    #expect(app.link === review)
    review.discard()
    #expect(app.incomingLink === review && app.link == nil && review.code == nil)
    app.reviewPairing(review)
    app.server.error = "Earlier failure"
    let api = try OCAPI(baseURL: review.server, token: "fixture")
    app.synchronizeWorkspace(api: api, profile: "fixture", restoredScope: api.scopeID)
    #expect(app.link == nil && app.sheet == nil && app.workspace?.api.scopeID == api.scopeID)
}

@Test @MainActor func pairingSurvivesWindowReopenAndInterruptedSheetDismissal() throws {
    let app = OpenCodeApplication()
    let origin = try #require(URL(string: "https://opencode.example"))
    let api = try OCAPI(baseURL: origin, token: "fixture")
    let address = try OCPairingReview(origin.appending(path: "auth/connect/fixture").absoluteString)
    app.reviewPairing(address)
    app.synchronizeWorkspace(api: api, profile: "fixture", restoredScope: api.scopeID)
    let workspace = try #require(app.workspace)
    #expect(app.sheet == .server && app.link === address)
    let revision = app.linkRevision
    let reopened = try OCPairingReview(origin.appending(path: "auth/connect/fixture").absoluteString)
    app.reviewPairing(reopened)
    #expect(app.linkRevision != revision)
    #expect(address.code == nil)
    app.reviewPairing(address)
    app.synchronizeWorkspace(api: api, profile: "fixture", restoredScope: api.scopeID)
    #expect(app.workspace === workspace)
    #expect(app.sheet == .server && app.link === reopened)

    app.present(.settings)
    app.reviewPairing(try OCPairingReview("https://opencode.example/#pair=queued"))
    app.synchronizeWorkspace(api: nil, profile: nil, restoredScope: api.scopeID)
    app.panelClosed(in: api.scopeID)
    #expect(app.workspace == nil && app.sheet == nil && app.link?.code == "queued")
    app.reviewPairing(try OCPairingReview("https://opencode.example/#pair=next"))
    #expect(app.link?.code == "next")
    let next = try OCAPI(baseURL: origin, token: "new-fixture")
    app.synchronizeWorkspace(api: next, profile: "fixture", restoredScope: api.scopeID)
    #expect(app.link == nil && app.sheet == nil && app.workspace?.api.scopeID == next.scopeID)
}

@Test @MainActor func panelChangesWaitForCoverDismissalAndRespectPairing() throws {
    let app = OpenCodeApplication()
    let api = try OCAPI(baseURL: #require(URL(string: "https://opencode.example")), token: "fixture")
    app.synchronizeWorkspace(api: api, profile: "fixture", restoredScope: api.scopeID)
    app.present(.connections)
    // The shortcut leaves an open sheet and its edits alone.
    app.settings()
    #expect(app.sheet == .connections)
    app.present(.settings)
    #expect(app.sheet == nil)
    app.panelClosed(in: api.scopeID)
    #expect(app.sheet == .settings)
    app.present(.connections)
    #expect(app.sheet == nil)
    app.panelClosed(in: api.scopeID)
    #expect(app.sheet == .connections)
    app.present(.project)
    app.reviewPairing(try OCPairingReview("https://opencode.example/#pair=invitation"))
    app.panelClosed(in: api.scopeID)
    #expect(app.sheet == .server && app.link?.code == "invitation")
}
