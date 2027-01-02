import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

struct OCPushClientTests {
    @Test func renewalUsesOneDeviceAndPreservesNativeSettings() async throws {
        let wire = PushWire()
        let store = MemoryPushStore()
        let client = try wire.client(store: store)
        #expect(try await client.info().environment == "production")
        #expect(try await client.current() == nil)
        let first = try await client.register(token: Data([0, 10, 255]), name: "Test Mac")
        #expect(try client.hasEnrollment())
        #expect(first.level == .all)
        #expect(try await client.setPaused(true).paused)
        #expect(try await client.setLevel(.attention).level == .attention)

        // Re-pairing the same origin and concurrent requests still use a single device/key.
        let repaired = try wire.client(store: store, suffix: "/")
        async let renewal = client.register(token: Data([1, 2, 255]), name: "Test Mac")
        async let concurrent = repaired.register(token: Data([1, 2, 255]), name: "Test Mac")
        for device in try await [renewal, concurrent] {
            #expect(device.id == first.id)
            #expect(device.paused)
            #expect(device.level == .attention)
        }
        let events = wire.events
        let sends = events.filter { $0.method == "PUT" }
        #expect(sends.count == 3)
        #expect(Set(sends.compactMap { $0.body["publicKey"].string }).count == 1)
        #expect(sends.allSatisfy { $0.body.object.keys.contains("settings") == false })
        #expect(sends.allSatisfy { $0.body["callbackURL"].string == wire.callback })
        #expect(events.filter { $0.path.hasPrefix("/apple-delivery/") }.allSatisfy { $0.authorization == nil })
        #expect(events.filter { $0.path.hasPrefix("/api/") }.allSatisfy { $0.authorization?.hasPrefix("Basic ") == true })
        #expect(events.first { $0.method == "POST" }?.body["token"] == "000aff")
        #expect(events.first { $0.method == "POST" }?.body["deviceID"].string == first.id)
        #expect(events.first { $0.method == "POST" }?.body["topic"] == "net.fixture.Unbound")
        #expect(events.first { $0.method == "POST" }?.body["environment"] == "production")
        #expect(events.suffix(8).map(\.method) == ["GET", "POST", "PUT", "GET", "GET", "POST", "PUT", "GET"])

        try await client.unregister()
        #expect(try !client.hasEnrollment())
        #expect(try await client.current() == nil)
        #expect(wire.events.last?.path == "/api/experimental/push/device/" + first.id)
        #expect(wire.events.last?.method == "DELETE")
        let reenabled = try await client.register(token: Data([0, 10, 255]), name: "Test Mac")
        #expect(reenabled.id == first.id)
    }

    @Test(arguments: [PushWire.Failure.redirect, .topic, .route, .expired])
    fileprivate func rejectsUnexpectedRelayWithoutWritingToOpenCode(failure: PushWire.Failure) async throws {
        let wire = PushWire(failure: failure)
        let client = try wire.client()
        await #expect(throws: OCError.self) {
            try await client.register(token: Data([0]), name: "Test Mac")
        }
        #expect(wire.events.allSatisfy { $0.path.hasPrefix("/apple-delivery/") && $0.authorization == nil })
        #expect(try !client.hasEnrollment())
    }

    @Test(arguments: [PushWire.Failure.enrollmentForbidden, .infoForbidden, .enrollmentUnavailable, .wrongEnrollmentURL])
    fileprivate func explainsAccountMismatchOnlyForRefusedEnrollment(failure: PushWire.Failure) async throws {
        let wire = PushWire(failure: failure)
        let client = try wire.client()
        do {
            _ = try await client.register(token: Data([0]), name: "Test iPhone")
            Issue.record("Registration should have failed")
        } catch let error as OCError {
            let message = try #require(error.errorDescription)
            if failure == .enrollmentForbidden {
                #expect(message.contains("Tailscale account"))
            } else {
                #expect(message == "This server’s Apple notification relay is unavailable.")
            }
        }
        let paths = failure == .infoForbidden
            ? ["/apple-delivery/info"] : ["/apple-delivery/info", "/apple-delivery/register"]
        #expect(wire.events.map(\.path) == paths)
        #expect(try !client.hasEnrollment())
    }

    @Test func anUnreadRegistrationStaysOnForAnEnrolledDevice() {
        // Before the server's record has been read (after launch, offline, or a failed read), an enrolled device stays on.
        #expect(OCPushClient.reportsOn(enrolled: true, device: nil))
        #expect(!OCPushClient.reportsOn(enrolled: false, device: nil))
    }

    @Test func aCheckedValidRegistrationReportsOnUnlessSilenced() async throws {
        let phone = try PushWire().client()
        let device = try await phone.register(token: Data([0]), name: "Test iPhone")
        #expect(OCPushClient.reportsOn(enrolled: true, device: device, checked: true))
        let paused = try await phone.setPaused(true)
        #expect(!OCPushClient.reportsOn(enrolled: true, device: paused, checked: true))
        let active = try await phone.setPaused(false)
        #expect(OCPushClient.reportsOn(enrolled: true, device: active, checked: true))
        let muted = try await phone.setLevel(.none)
        #expect(!OCPushClient.reportsOn(enrolled: true, device: muted, checked: true))
    }

    @Test func aCheckedMissingOrExpiredRegistrationReportsOff() async throws {
        let wire = PushWire()
        let phone = try wire.client()
        let device = try await phone.register(token: Data([0]), name: "Test iPhone")
        // The server has no record for this device.
        #expect(!OCPushClient.reportsOn(enrolled: true, device: nil, checked: true))
        wire.expireDevice()
        let stale = try #require(try await phone.registration())
        #expect(stale.id == device.id && stale.expiresAt <= Date())
        #expect(!OCPushClient.reportsOn(enrolled: true, device: stale, checked: true))
    }

    @Test func anExpiredRegistrationStaysKnownForRenewalAndReportsOff() async throws {
        let wire = PushWire()
        let phone = try wire.client()
        let enrolled = try await phone.register(token: Data([0]), name: "Test iPhone")
        #expect(OCPushClient.reportsOn(enrolled: true, device: enrolled, checked: true))
        #expect(!OCPushClient.reportsOn(enrolled: false, device: enrolled, checked: true))
        #expect(!OCPushClient.reportsOn(enrolled: true, device: nil, checked: true))
        let paused = try await phone.setPaused(true)
        #expect(!OCPushClient.reportsOn(enrolled: true, device: paused, checked: true))
        _ = try await phone.setPaused(false)

        wire.expireDevice()
        #expect(try await phone.current() == nil)
        let stale = try #require(try await phone.registration())
        #expect(stale.id == enrolled.id && stale.expiresAt <= Date())
        #expect(!OCPushClient.reportsOn(enrolled: true, device: stale, checked: true))

        // Renewal sees the expired record instead of treating it as removed by another client.
        let renewed = try await phone.register(token: Data([2]), name: "Test iPhone")
        #expect(renewed.id == enrolled.id && renewed.expiresAt > Date())
        #expect(try await phone.current()?.id == enrolled.id)
    }

    @Test func onlyVerifiedDeviceEnablesRenewalOnThatOrigin() async throws {
        let store = MemoryPushStore()
        let wrongDevice = try PushWire(failure: .wrongDevice).client(store: store)
        await #expect(throws: OCError.self) {
            try await wrongDevice.register(token: Data([0]), name: "Test Mac")
        }
        #expect(try !wrongDevice.hasEnrollment())

        let first = try PushWire().client(store: store)
        let second = try PushWire().client(store: store)
        let a = try await first.register(token: Data([0]), name: "Test Mac")
        #expect(try first.hasEnrollment())
        #expect(try !second.hasEnrollment())
        let b = try await second.register(token: Data([0]), name: "Test Mac")
        #expect(a.id != b.id)
    }

    @Test func aChannelsOwnChoiceWinsOverThePhones() throws {
        func choice(_ devices: [OCValue], _ sessions: OCValue = [:]) throws -> OCPushChoice {
            try OCPushChoice(["devices": .array(devices), "sessions": sessions], sessionID: "ses_1")
        }
        func phone(_ level: OCValue) -> OCValue { ["settings": ["default": level]] }

        let fresh = try choice([])
        #expect(fresh.own == nil && fresh.level == .all && fresh.isOn && !fresh.hasPhones)
        let shared = try choice([phone("attention"), phone("attention")])
        #expect(shared.level == .attention && shared.levelWhenOn == .attention && shared.hasPhones)
        let mixed = try choice([phone("all"), phone("none")])
        #expect(mixed.level == nil && mixed.isOn && mixed.levelWhenOn == .attention)
        let quiet = try choice([phone("none")])
        #expect(!quiet.isOn && quiet.levelWhenOn == .attention)
        let own = try choice([phone("all")], ["ses_1": ["level": "none"], "ses_2": ["level": "attention"]])
        #expect(own.own == OCPushLevel.none && !own.isOn && own.levelWhenOn == .all)
        #expect(throws: OCError.self) { try OCPushChoice(["devices": []], sessionID: "ses_1") }
    }

    @Test func choosingForAChannelLeavesThePhonesAlone() async throws {
        let wire = PushWire()
        let client = try wire.client()
        try await client.choose(.attention, for: "ses_1")
        let event = try #require(wire.events.first)
        #expect(wire.events.count == 1 && event.method == "PUT")
        #expect(event.path == "/api/experimental/push/session/ses_1")
        #expect(event.body == ["level": "attention"])
        #expect(try await client.choice(for: "ses_1").own == .attention)
    }

    @Test func loopbackHTTPNeverReceivesAPNsToken() async throws {
        let wire = PushWire(host: "localhost")
        let client = try wire.client(scheme: "http")
        await #expect(throws: OCError.self) {
            try await client.register(token: Data([0]), name: "Test Mac")
        }
        #expect(wire.events.isEmpty)
    }

    @Test func unconfiguredBuildDoesNotContactRelayOrCreateIdentity() async throws {
        let wire = PushWire()
        let store = MemoryPushStore()
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "net.fixture.Trial")
        let client = try wire.client(store: store, topic: profile.pushTopic)
        await #expect(throws: OCError.self) {
            try await client.register(token: Data([0]), name: "Test iPhone")
        }
        #expect(wire.events.isEmpty)
        #expect(store.load(wire.origin) == nil)
    }

    @Test func relayStateDistinguishesCompatibleIncompatibleAndTemporaryFailures() async throws {
        let compatibleWire = PushWire()
        let compatible = try compatibleWire.client()
        #expect(try await compatible.relayState() == .compatible)

        for failure in [PushWire.Failure.topic, .environment, .infoForbidden, .redirect] {
            let client = try PushWire(failure: failure).client()
            #expect(try await client.relayState() == .incompatible, "\(failure)")
        }
        let wrongEnvironment = try PushWire(failure: .environment).client()
        await #expect(throws: OCError.self) { _ = try await wrongEnvironment.info() }

        for status in [408, 425, 429, 500, 502, 503] {
            let client = try PushWire { _, _ in (status, .null) }.client()
            #expect(try await client.relayState() == .unreachable, "\(status)")
        }
        for status in [400, 401, 403, 404] {
            let client = try PushWire { _, _ in (status, .null) }.client()
            #expect(try await client.relayState() == .incompatible, "\(status)")
        }

        let noTopicWire = PushWire()
        let noTopic = try noTopicWire.client(topic: nil)
        #expect(try await noTopic.relayState() == .incompatible)
        #expect(noTopicWire.events.isEmpty)
    }

    @Test func relayStateCancellationIsNotReportedAsIncompatible() async throws {
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let response = DispatchSemaphore(value: 0)
        let wire = PushWire { method, path in
            if method == "GET", path == "/apple-delivery/info" {
                arrived.yield(())
                if response.wait(timeout: .now() + 6) == .timedOut { return (500, .null) }
            }
            return (200, ["version": 1, "topic": "net.fixture.Unbound", "environment": "production"])
        }
        let client = try wire.client()
        let pending = Task { try await client.relayState() }
        var started = false
        for await _ in arrivals { started = true; break }
        #expect(started)
        pending.cancel()
        response.signal()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(wire.events.map(\.path) == ["/apple-delivery/info"])
    }

    @Test func opensStockNodeCryptoBoxesAndRejectsTheWrongDeviceOrAlteredBytes() throws {
        let wire = PushWire()
        let store = MemoryPushStore()
        let client = try wire.client(store: store)
        // Fixed, publicly known P-256 test scalars 1 and 2. Node generated the boxes
        // with OpenCode's HKDF info, device-ID salt, authenticated data and combined format.
        let identityJSON = """
        {"id":"12345678-1234-4321-9876-123456789abc",
         "privateKeyBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=",
         "serverPublicKey":"\(PushWire.serverKey)"}
        """
        let identity = try JSONDecoder().decode(OCPushIdentity.self, from: Data(identityJSON.utf8))
        store.save(identity, for: wire.origin)
        let box = "AAECAwQFBgcICQoL1pQsVPI1D3g2ZA5vI0o4hoDwcoBoGQDkGqes1mtwYR9LRlY3TZCQFl+8ww3tcWohMCpQbNdggr9BHyGU6EO/MwuvFvUE+k9d9Ixiyf1bFp9RCq5rEs2JwupyQMdV7BVJf2WIeFCrMTflmnU+roXnMPKE0Nev0uFLrVEEQWE7Cd+NWMuKAfn/v0MX1L7KXrcUyLdh4egXwNrJeHQ4LuGIrOvH8MO7OxKZpolEKA=="
        let message = try client.open(deviceID: identity.id, box: box)
        #expect(message.version == 1)
        #expect(message.type == "turn")
        #expect(message.id == "turn")
        #expect(message.sessionID == "ses_parent")
        #expect(message.directory == "/fixture")
        #expect(message.time == Date(timeIntervalSince1970: 1_795_644_290.720))
        #expect(message.body == "Finished")

        let clearBox = "AAECAwQFBgcICQoMfNAigv8d8+vpb8d0neEXrxAuddQAYhYNU6Tp/k1HVv2Ou7+2Cg69t+HecnM1oy2qAMsfX3/h5nURQUUWsuibIVtyIAV3bHcm+dk="
        let clear = try client.open(deviceID: identity.id, box: clearBox)
        #expect(clear.type == "clear")
        #expect(clear.ids == ["turn"])
        #expect(clear.body == nil)
        let futureBox = "AAECAwQFBgcICQoN/6rs2ypdSyLBdVZWHWUPFtPRDe8KdpdBs6h3iw50k0o+HK8u1CRfzsZ5YqqEm7k1AhKUn+HRqVUFuVb/JU+ih30lP6dt2z0EA9Pk"
        let future = try client.open(deviceID: identity.id, box: futureBox)
        #expect(future.version == 2)
        #expect(future.body == "Fallback")
        #expect(future.time == nil)
        #expect(throws: OCError.self) { try client.open(deviceID: UUID().uuidString.lowercased(), box: box) }
        #expect(throws: OCError.self) { try client.open(deviceID: identity.id, box: "B" + box.dropFirst()) }
    }
}

@MainActor
struct OCLostDeviceClientTests {
    nonisolated private static let tablet = "00000000-0000-4000-8000-000000000001"
    nonisolated private static let phone = "00000000-0000-4000-8000-000000000002"
    nonisolated private static let another = "00000000-0000-4000-8000-000000000003"
    nonisolated private static let registered = 1_797_552_000_000

    @Test func stopsOnlyTheSelectedRegistrationAndChecksTheServerAgain() async throws {
        let rows = Mutex([Self.record(Self.tablet, "iPad"), Self.record(Self.phone, "iPhone")])
        let wire = PushWire { method, path in
            if method == "DELETE" {
                rows.withLock { $0.removeAll { $0["id"].string == path.split(separator: "/").last.map(String.init) } }
                return (204, .null)
            }
            return (200, Self.response(rows.withLock { $0 }))
        }
        let client = try Self.client(wire)
        let initial = try await client.inventory()
        let tablet = try #require(initial.rows.first { $0.id == Self.tablet })

        let result = try await client.stopAlerts(to: tablet) { true }

        #expect(result.status == .absentWhenChecked)
        #expect(result.inventory.rows.map(\.id) == [Self.phone])
        #expect(wire.events.map(\.method) == ["GET", "GET", "DELETE", "GET"])
        #expect(wire.events.first { $0.method == "DELETE" }?.path == "/api/experimental/push/device/" + Self.tablet)
    }

    @Test(arguments: ["duplicate", "replaced", "local", "switched", "switched during check"])
    func refusesAnUncertainOrWrongTarget(_ condition: String) async throws {
        let store = MemoryPushStore()
        let identity = OCPushIdentity()
        let target = condition == "local" ? identity.id : Self.tablet
        let rows = Mutex([Self.record(target, "iPad")])
        let wire = PushWire { _, _ in (200, Self.response(rows.withLock { $0 })) }
        let client = try Self.client(wire, store: store)
        let initial = try await client.inventory()
        let tablet = try #require(initial.rows.first)
        if condition == "local" { store.save(identity, for: wire.origin) }
        if condition == "duplicate" {
            rows.withLock { $0.append(Self.record(Self.another, "iPad", Self.registered + 1000)) }
        }
        if condition == "replaced" {
            rows.withLock { $0 = [Self.record(target, "iPad", Self.registered + 1000)] }
        }

        if condition.hasPrefix("switched") {
            var checks = 0
            await #expect(throws: CancellationError.self) {
                try await client.stopAlerts(to: tablet) {
                    checks += 1
                    return condition == "switched during check" && checks == 1
                }
            }
            #expect(wire.events.count == (condition == "switched during check" ? 2 : 1))
        } else {
            let result = try await client.stopAlerts(to: tablet) { true }
            #expect(result.status == .changed)
            if condition == "local" { #expect(result.inventory.localIDs == Set([target])) }
        }
        #expect(wire.events.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: [true, false])
    func treatsALostDeleteResponseAsUncertainUntilReadBack(_ applied: Bool) async throws {
        let rows = Mutex([Self.record(Self.tablet, "iPad")])
        let wire = PushWire { method, _ in
            if method == "DELETE" {
                if applied { rows.withLock { $0.removeAll() } }
                return (500, .null)
            }
            return (200, Self.response(rows.withLock { $0 }))
        }
        let client = try Self.client(wire)
        let before = try await client.inventory()
        let tablet = try #require(before.rows.first)

        let result = try await client.stopAlerts(to: tablet) { true }

        #expect(result.status == (applied ? .absentWhenChecked : .stillRegistered))
        #expect(result.inventory.rows.isEmpty == applied)
        #expect(wire.events.map(\.method) == ["GET", "GET", "DELETE", "GET"])
    }

    @Test func aFailedVerificationDoesNotReportSuccessOrRetryTheDelete() async throws {
        let deleted = Mutex(false)
        let wire = PushWire { method, _ in
            if method == "DELETE" {
                deleted.withLock { $0 = true }
                return (204, .null)
            }
            return deleted.withLock { $0 } ? (500, .null) : (200, Self.response([Self.record(Self.tablet, "iPad")]))
        }
        let client = try Self.client(wire)
        let before = try await client.inventory()
        let tablet = try #require(before.rows.first)

        await #expect(throws: OCError.self) { try await client.stopAlerts(to: tablet) { true } }
        #expect(wire.events.map(\.method) == ["GET", "GET", "DELETE", "GET"])
    }

    @Test func onlyTheLocalUUIDMarksThisDeviceAndUnverifiedNamesStayPrivate() async throws {
        let store = MemoryPushStore()
        let identity = OCPushIdentity()
        let wire = PushWire { _, _ in
            (200, Self.response([Self.record(identity.id, "iPhone"), Self.record(Self.phone, "This device / private name")]))
        }
        store.save(identity, for: wire.origin)

        let inventory = try await Self.client(wire, store: store).inventory()

        #expect(inventory.localIDs == Set([identity.id]))
        #expect(inventory.rows.first { $0.id == Self.phone }?.kind == .apple)
        #expect(inventory.rows.first { $0.id == identity.id }?.kind == .iPhone)
    }

    @Test(arguments: ["https", "http"])
    func protectsEveryLocalRegistrationAcrossServerAliases(_ scheme: String) async throws {
        let store = MemoryPushStore()
        let first = OCPushIdentity()
        let second = OCPushIdentity()
        store.save(first, for: "https://first-fixture.invalid")
        store.save(second, for: "https://second-fixture.invalid")
        let wire = PushWire(host: scheme == "http" ? "127.0.0.1" : "third-fixture.invalid") { _, _ in
            (200, Self.response([Self.record(first.id, "iPad"), Self.record(second.id, "iPad"),
                                 Self.record(Self.tablet, "iPad")]))
        }
        let client = try Self.client(wire, store: store, scheme: scheme)

        let inventory = try await client.inventory()
        let local = try #require(inventory.rows.first { $0.id == first.id })
        let remote = try #require(inventory.rows.first { $0.id == Self.tablet })

        #expect(inventory.localIDs == Set([first.id, second.id]))
        #expect(!inventory.canStop(local))
        #expect(inventory.canStop(remote))
        let result = try await client.stopAlerts(to: local) { true }
        #expect(result.status == .changed)
        #expect(wire.events.map(\.method) == ["GET", "GET"])
    }

    @Test(arguments: [false, true])
    func anInvalidatedGenerationCannotDeleteOrPublishFromASuspendedRead(_ afterDelete: Bool) async throws {
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let response = DispatchSemaphore(value: 0)
        let gets = Mutex(0)
        let pausedRead = afterDelete ? 3 : 2
        let wire = PushWire { method, _ in
            if method == "DELETE" { return (204, .null) }
            let count = gets.withLock { $0 += 1; return $0 }
            if count == pausedRead {
                arrived.yield(())
                if response.wait(timeout: .now() + 6) == .timedOut { return (500, .null) }
            }
            return (200, Self.response(count == 3 ? [] : [Self.record(Self.tablet, "iPad")]))
        }
        let client = try Self.client(wire)
        let before = try await client.inventory()
        let row = try #require(before.rows.first)
        let activity = OCLostDeviceActivity()
        activity.setActive(true)
        let generation = try #require(activity.generation)

        let pending = Task {
            defer { arrived.finish() }
            return try await client.stopAlerts(to: row) { activity.generation == generation }
        }
        var suspended = false
        for await _ in arrivals { suspended = true; break }
        try #require(suspended)
        activity.setActive(false)
        activity.setActive(true)
        #expect(activity.generation != generation)
        response.signal()

        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(wire.events.map(\.method) == (afterDelete ? ["GET", "GET", "DELETE", "GET"] : ["GET", "GET"]))
    }

    @Test func readbackAbsenceDoesNotPreventAnAlreadyStartedRenewal() async throws {
        let wire = PushWire()
        let phone = try wire.client()
        let enrollment = try await phone.register(token: Data([1]), name: "iPad")
        // The real renewal path checks current before it asks APNs for a token.
        #expect(try await phone.current()?.id == enrollment.id)
        let other = try Self.client(wire)
        let inventory = try await other.inventory()
        let target = try #require(inventory.rows.first)

        let readback = try await other.stopAlerts(to: target) { true }
        #expect(readback.status == .absentWhenChecked)
        #expect(try await phone.current() == nil)
        // Resume the renewal that already passed the existing-registration check.
        let renewed = try await phone.register(token: Data([2]), name: "iPad")
        let afterRenewal = try await other.inventory()

        #expect(renewed.id == enrollment.id)
        #expect(afterRenewal.rows.map(\.id) == [enrollment.id])
    }

    @Test func aDuplicateIDIsNotPresentedAsTwoTargetsOrTreatedAsAnEmptyList() async throws {
        let row = Self.record(Self.tablet, "iPad")
        let wire = PushWire { _, _ in (200, Self.response([row, row])) }
        let client = try Self.client(wire)

        await #expect(throws: OCError.self) { try await client.inventory() }
        #expect(wire.events.map(\.method) == ["GET"])
    }

    private static func client(_ wire: PushWire, store: MemoryPushStore = MemoryPushStore(),
                               scheme: String = "https") throws -> OCLostDeviceClient {
        OCLostDeviceClient(api: try wire.client(scheme: scheme).api, localRegistrations: store)
    }

    nonisolated private static func record(_ id: String, _ name: String, _ date: Int = 1_797_552_000_000) -> OCValue {
        ["id": .string(id), "name": .string(name), "platform": "ios",
         "time": ["created": .number(Decimal(date)), "updated": .number(Decimal(date))],
         "expiresAt": 4_102_444_800_000, "settings": ["default": "all"], "paused": false, "sessions": [:]]
    }

    nonisolated private static func response(_ rows: [OCValue]) -> OCValue {
        ["data": ["devices": .array(rows), "settings": ["paused": false], "sessions": [:]]]
    }
}

private final class MemoryPushStore: OCPushIdentityStore, OCPushLocalRegistrationLookup {
    private let identities = Mutex<[String: OCPushIdentity]>([:])
    func load(_ origin: String) -> OCPushIdentity? { identities.withLock { $0[origin] } }
    func save(_ identity: OCPushIdentity, for origin: String) { identities.withLock { $0[origin] = identity } }
    func localRegistrationIDs(matching candidates: Set<String>) -> Set<String> {
        identities.withLock { candidates.intersection($0.values.map(\.id)) }
    }
}

private final class PushWire: Sendable {
    struct Event: Sendable {
        let path: String
        let method: String
        let authorization: String?
        let body: OCValue
    }

    enum Failure: Sendable {
        case redirect, topic, environment, route, expired, wrongDevice
        case enrollmentForbidden, infoForbidden, enrollmentUnavailable, wrongEnrollmentURL
    }

    static let serverKey = "BHzyexiNA09+ilI4AwS1GsPAiWnid/IbNaYLSPxHZpl4B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E="
    static let fixtures = Mutex<[String: PushWire]>([:])
    let host: String
    let failure: Failure?
    private let reply: (@Sendable (String, String) -> (Int, OCValue))?
    private let state = Mutex(State())

    private struct State {
        var events: [Event] = []
        var device: OCValue = .null
        var sessions: OCValue = [:]
    }

    init(host: String = UUID().uuidString.lowercased() + ".invalid", failure: Failure? = nil,
         reply: (@Sendable (String, String) -> (Int, OCValue))? = nil) {
        self.host = host
        self.failure = failure
        self.reply = reply
        Self.fixtures.withLock { $0[host] = self }
    }

    var origin: String { "https://" + host + ":8443" }
    var callback: String { origin + "/apple-delivery/v2/notify/" + String(repeating: "A", count: 32) }
    var events: [Event] { state.withLock { $0.events } }

    func expireDevice() {
        state.withLock { $0.device["expiresAt"] = .number(Decimal(Int(Date().timeIntervalSince1970 * 1000) - 60_000)) }
    }

    func client(store: MemoryPushStore = MemoryPushStore(), scheme: String = "https", suffix: String = "",
                topic: String? = "net.fixture.Unbound") throws -> OCPushClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushWireProtocol.self]
        let transport = URLSession(configuration: config, delegate: OCSessionDelegate(), delegateQueue: nil)
        let base = try #require(URL(string: scheme + "://" + host + ":8443" + suffix))
        let api = try OCAPI(baseURL: base, token: "fixture-pairing", transport: transport)
        return OCPushClient(api: api, store: store, relayTransport: transport, topic: topic)
    }

    func respond(to request: URLRequest) -> (Int, OCValue) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? ""
        let body = Self.body(of: request)
        return state.withLock { state in
            state.events.append(Event(path: path, method: method,
                                      authorization: request.value(forHTTPHeaderField: "Authorization"), body: body))
            if let reply { return reply(method, path) }
            switch (method, path) {
            case ("GET", "/apple-delivery/info"):
                if failure == .redirect { return (302, .null) }
                if failure == .infoForbidden { return (403, .null) }
                return (200, ["version": 1, "topic": .string(failure == .topic ? "wrong.topic" : "net.fixture.Unbound"),
                              "environment": .string(failure == .environment ? "development" : "production")])
            case ("POST", "/apple-delivery/register"):
                if failure == .enrollmentForbidden || failure == .wrongEnrollmentURL { return (403, .null) }
                if failure == .enrollmentUnavailable { return (502, .null) }
                let expires = failure == .expired ? 0 : Int(Date().timeIntervalSince1970 * 1000) + 600_000
                let route = failure == .route ? "https://wrong.invalid/token" : String(repeating: "A", count: 32)
                return (200, ["route": .string(route), "expiresAt": .number(Decimal(expires))])
            case ("GET", "/api/experimental/push"):
                let devices: [OCValue] = state.device == .null ? [] : [state.device]
                return (200, ["data": ["devices": .array(devices), "sessions": state.sessions]])
            case ("PUT", _) where path.hasPrefix("/api/experimental/push/session/"):
                state.sessions[String(path.split(separator: "/").last ?? "")] = body
                return (200, ["data": body])
            case ("PUT", _):
                let id = failure == .wrongDevice ? "wrong-device" : String(path.split(separator: "/").last ?? "")
                state.device = ["id": .string(id), "name": body["name"], "platform": body["platform"],
                                "paused": state.device["paused"].bool.map(OCValue.bool) ?? false,
                                "settings": state.device["settings"] == .null ? ["default": "all"] : state.device["settings"],
                                "expiresAt": body["expiresAt"],
                                "time": ["created": 1_797_552_000_000, "updated": 1_797_552_000_000]]
                return (200, ["data": ["publicKey": .string(Self.serverKey)]])
            case ("PATCH", _):
                body.object.forEach { state.device[$0.key] = $0.value }
                return (200, ["data": state.device])
            case ("DELETE", _):
                state.device = .null
                return (204, .null)
            default:
                return (404, .null)
            }
        }
    }

    private static func body(of request: URLRequest) -> OCValue {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            var count = stream.read(&buffer, maxLength: buffer.count)
            while count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                count = stream.read(&buffer, maxLength: buffer.count)
            }
        }
        return (try? JSONDecoder().decode(OCValue.self, from: data)) ?? .null
    }
}

private final class PushWireProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return PushWire.fixtures.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let fixture = PushWire.fixtures.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, value) = fixture.respond(to: request)
        let headers = status == 302 ? ["Location": "/unexpected"] : ["Content-Type": "application/json"]
        let responseURL = fixture.failure == .wrongEnrollmentURL && url.path == "/apple-delivery/register"
            ? url.appending(path: "unexpected") : url
        guard let response = HTTPURLResponse(url: responseURL, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status != 204, let data = try? JSONEncoder().encode(value) {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
