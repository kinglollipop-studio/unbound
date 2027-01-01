import Foundation
import Observation

struct OCLostDeviceRegistration: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case iPhone, iPad, apple, android, other
    }

    let id: String
    let kind: Kind
    let registeredAt: Date
    private let registeredMilliseconds: Int

    init(_ value: OCValue) throws {
        guard let id = value["id"].string, UUID(uuidString: id)?.uuidString.lowercased() == id,
              let name = value["name"].string, let platform = value["platform"].string,
              let registered = value["time"]["created"].int, (0...9_007_199_254_740_991).contains(registered) else {
            throw OCError("OpenCode returned an invalid notification registration.")
        }
        self.id = id
        registeredMilliseconds = registered
        registeredAt = Date(timeIntervalSince1970: Double(registered) / 1000)
        // Names are client-supplied. Only recognize the generic labels we already send.
        kind = switch (platform, name) {
        case ("ios", "iPhone"): .iPhone
        case ("ios", "iPad"): .iPad
        case ("ios", _): .apple
        case ("android", _): .android
        default: .other
        }
    }
}

struct OCLostDeviceInventory: Sendable {
    let rows: [OCLostDeviceRegistration]
    let localIDs: Set<String>

    func canStop(_ row: OCLostDeviceRegistration, calendar: Calendar = .current) -> Bool {
        guard !localIDs.contains(row.id), rows.contains(row) else { return false }
        // Rows with the same visible label and date don't identify which device is lost.
        return !rows.contains {
            !localIDs.contains($0.id) && $0.id != row.id && $0.kind == row.kind &&
                calendar.isDate($0.registeredAt, inSameDayAs: row.registeredAt)
        }
    }
}

@MainActor @Observable
final class OCLostDeviceActivity {
    private(set) var generation: UUID?

    func setActive(_ active: Bool) {
        guard active != (generation != nil) else { return }
        generation = active ? UUID() : nil
    }
}

@MainActor
struct OCLostDeviceClient {
    enum Status: Equatable { case absentWhenChecked, changed, stillRegistered }

    private static let path = "/api/experimental/push"
    let api: OCAPI
    var localRegistrations: any OCPushLocalRegistrationLookup = OCPushKeychain()

    func inventory() async throws -> OCLostDeviceInventory {
        let response = try await api.get(Self.path)
        guard case let .array(devices) = response["data"]["devices"] else {
            throw OCError("OpenCode returned invalid notification settings.")
        }
        let rows = try devices.map(OCLostDeviceRegistration.init)
        let ids = Set(rows.map(\.id))
        guard ids.count == rows.count else {
            throw OCError("OpenCode returned duplicate notification registrations.")
        }
        let own = try localRegistrations.localRegistrationIDs(matching: ids)
        return OCLostDeviceInventory(rows: rows.sorted {
            if own.contains($0.id) != own.contains($1.id) { return own.contains($0.id) }
            if $0.registeredAt != $1.registeredAt { return $0.registeredAt > $1.registeredAt }
            return $0.id < $1.id
        }, localIDs: own)
    }

    func stopAlerts(to target: OCLostDeviceRegistration, calendar: Calendar = .current,
                    whileCurrent isCurrent: @MainActor () -> Bool) async throws
        -> (status: Status, inventory: OCLostDeviceInventory) {
        try requireCurrent(isCurrent)
        let before = try await inventory()
        let canStop = before.canStop(target, calendar: calendar)
        try requireCurrent(isCurrent)
        guard canStop else { return (.changed, before) }

        do {
            try await api.send("DELETE", Self.path + "/device/" + OCAPI.segment(target.id))
        } catch {
            // A lost response doesn't tell us whether OpenCode processed the request.
            // Check the server; never repeat the DELETE without another confirmation.
            try requireCurrent(isCurrent)
        }
        try requireCurrent(isCurrent)
        let after = try await inventory()
        try requireCurrent(isCurrent)
        return (after.rows.contains { $0.id == target.id } ? .stillRegistered : .absentWhenChecked, after)
    }

    private func requireCurrent(_ isCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }
}
