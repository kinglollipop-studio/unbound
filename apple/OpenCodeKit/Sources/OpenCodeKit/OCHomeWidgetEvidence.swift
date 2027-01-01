import Foundation

enum OCHomeWidgetEvidence {
    struct Counts: Sendable {
        var needs: OCHomeWidgetSnapshot.Count?
        var activity: OCHomeWidgetSnapshot.Count?
    }

    struct Requests: Sendable {
        var decisions: [String: [OCTaskDecision]] = [:]
        var verified: Set<String> = []
        var complete = false
    }

    struct RequestPlan {
        let folders: [String: Set<String>]
        let coversBoard: Bool
        private let locations: OCAPI.LoadedLocations

        init?(board: OCTaskDirectory, scope: OCTaskLocationScope) {
            guard let loaded = scope.loaded, let local = scope.loadedLocal else { return nil }
            var folders: [String: Set<String>] = [:]
            var coversBoard = true
            for session in board.channels + board.tasks.filter({ $0.session.parentID != nil }).map(\.session) {
                guard let path = session.directory, !path.isEmpty else { coversBoard = false; continue }
                // Requests only live in loaded locations. Don't wake a quiet folder to count it.
                guard loaded.contains(path) else { continue }
                // The folder query addresses the default workspace, not another workspace at the same path.
                guard session.workspaceID == nil, local.contains(path) else { coversBoard = false; continue }
                folders[path, default: []].insert(session.id)
            }
            self.folders = folders
            self.coversBoard = coversBoard
            locations = .init(directories: loaded, local: local)
        }

        func stillLoaded(_ api: OCAPI) async -> Bool {
            (try? await api.loadedLocations()) == locations
        }
    }

    static func counts(sessions: OCTaskInventory.Read, board: OCTaskDirectory, active: Set<String>?,
                       jobs: [String: [OCTaskJob]]?, requests: Requests, at date: Date) -> Counts {
        guard sessions.verified else { return .init() }
        let waiting = requests.complete ? requests.decisions.values.flatMap { $0 } : nil
        let requestCount = waiting.map { OCHomeWidgetSnapshot.Count(value: Set($0.map(\.id)).count, verifiedAt: date) }
        let known = Set(sessions.rows.map(\.id))
        guard let active, let jobs, active.union(jobs.keys).isSubset(of: known) else {
            return Counts(needs: requestCount)
        }
        let liveJobs = OCTaskJob.settled(jobs, sessions: sessions.rows, active: active, now: date).jobs
        let work = board.tasks.filter { $0.session.parentID != nil && (active.contains($0.id) || liveJobs[$0.id] != nil) }
        guard waiting != nil || work.isEmpty else { return Counts(needs: requestCount) }
        let blocked = Set((waiting ?? []).map(\.sessionID))
        return Counts(needs: requestCount, activity: .init(value: work.count { !blocked.contains($0.id) }, verifiedAt: date))
    }

    // A complete folder reply can replace per-chat probes for that same folder.
    static func requests(in response: OCValue, folder: String, owners: Set<String>,
                         kind: OCTaskDecision.Kind) -> [OCTaskDecision]? {
        guard response["location"]["directory"].string == folder, response["location"]["workspaceID"] == .null,
              case let .array(rows) = response["data"] else {
            return nil
        }
        var result: [OCTaskDecision] = []
        for row in rows {
            // Directory-level forms can be unassigned; they have no Needs you row.
            if kind == .form, row["sessionID"] == .null, row["id"].string?.isEmpty == false { continue }
            guard let owner = row["sessionID"].string, !owner.isEmpty,
                  let decision = OCTaskDecision(sessionID: owner, kind: kind, raw: row) else { return nil }
            if owners.contains(owner) { result.append(decision) }
        }
        return result
    }

    static func readRequests(in folders: [String: Set<String>], api: OCAPI,
                             canRead: @escaping @MainActor @Sendable (String) -> Bool) async -> Requests {
        var evidence = Requests(complete: true)
        for (path, owners) in folders.sorted(by: { $0.key < $1.key }) {
            guard !Task.isCancelled else { return .init() }
            guard await canRead(path) else { evidence.complete = false; continue }
            let query = OCAPI.location(path)
            async let permissions = api.getWidgetInventory("/api/permission/request", query: query)
            async let forms = api.getWidgetInventory("/api/form", query: query)
            guard let (permissionRows, formRows) = try? await (permissions, forms),
                  let asks = requests(in: permissionRows, folder: path, owners: owners, kind: .permission),
                  let questions = requests(in: formRows, folder: path, owners: owners, kind: .form),
                  !Task.isCancelled, await canRead(path) else { evidence.complete = false; continue }
            evidence.verified.formUnion(owners)
            for row in asks + questions { evidence.decisions[row.sessionID, default: []].append(row) }
        }
        return evidence
    }
}
