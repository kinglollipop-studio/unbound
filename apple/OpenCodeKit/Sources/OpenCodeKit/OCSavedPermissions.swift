import Foundation

struct OCSavedPermission: Equatable, Identifiable, Sendable {
    let id: String
    let projectID: String
    let action: String
    let resource: String
    private let recordedTime: OCValue
    var created: Date { Date(timeIntervalSince1970: Double(recordedTime["created"].int ?? 0) / 1000) }

    init(_ row: OCValue) throws {
        guard let id = row["id"].string, id.hasPrefix("psv_"), id.count > 4,
              id.utf8.count <= 128, OCAPI.segment(id) == id,
              let project = row["projectID"].string, !project.isEmpty,
              let action = row["action"].string,
              let resource = row["resource"].string,
              row["time"]["created"].int != nil, row["time"]["updated"].int != nil else {
            throw OCError("OpenCode returned an invalid saved permission.")
        }
        self.id = id
        projectID = project
        self.action = action
        self.resource = resource
        recordedTime = row["time"]
    }
}

struct OCSavedPermissionClient: Sendable {
    let api: OCAPI
    let session: OCSession

    func list() async throws -> [OCSavedPermission] {
        let current = try await OCSessionClient(api: api).session(session.id)
        guard let projectID = session.projectID, !projectID.isEmpty,
              let directory = session.directory, directory.hasPrefix("/"),
              current.projectID == projectID, current.directory == directory else {
            throw OCError("OpenCode couldn’t confirm the project for this session.", status: 409)
        }
        return try await Self.list(api, directory: directory, projectID: projectID)
    }

    /// OpenCode answers for the project named in the query, so one open folder is enough to read any project’s choices.
    /// Without a project it answers for the folder's own.
    static func list(_ api: OCAPI, directory: String, projectID: String? = nil) async throws -> [OCSavedPermission] {
        var query = OCAPI.location(directory)
        query["projectID"] = projectID
        let result = try await api.get("/api/permission/saved", query: query)
        guard case .array(let data) = result["data"] else {
            throw OCError("OpenCode did not provide a saved permission list.")
        }
        let rows = try data.map(OCSavedPermission.init)
        guard rows.allSatisfy({ $0.projectID == projectID ?? rows.first?.projectID }),
              Set(rows.map(\.id)).count == rows.count else {
            throw OCError("OpenCode returned permissions outside the requested project.")
        }
        return rows
    }

    static func revoke(_ row: OCSavedPermission, api: OCAPI, directory: String, allowMissing: Bool = false) async throws {
        let rows = try await list(api, directory: directory, projectID: row.projectID)
        if allowMissing, !rows.contains(where: { $0.id == row.id }) { return }
        guard rows.contains(row) else {
            throw OCError("This choice changed on the server. Check it again before removing it.", status: 409)
        }
        try Task.checkCancellation()
        try await api.send("DELETE", path(row.id))
        guard try await !list(api, directory: directory, projectID: row.projectID).contains(where: { $0.id == row.id }) else {
            throw OCError("OpenCode still reports this saved permission.")
        }
    }

    func edit(_ row: OCSavedPermission, action: String, resource: String) async throws {
        guard Self.valid(action), Self.valid(resource) else {
            throw OCError("Enter an action and a resource.")
        }
        try verify(row, in: await list())
        var changes: [String: OCValue] = [:]
        if action != row.action { changes["action"] = .string(action) }
        if resource != row.resource { changes["resource"] = .string(resource) }
        guard !changes.isEmpty else { return }
        let value = try await api.send("PATCH", Self.path(row.id), body: .object(changes))
        let saved = try OCSavedPermission(value["data"])
        guard saved.id == row.id, saved.projectID == row.projectID,
              saved.action == action, saved.resource == resource else {
            throw OCError("OpenCode could not confirm the permission edit.")
        }
    }

    func revoke(_ row: OCSavedPermission, allowMissing: Bool = false) async throws {
        let rows = try await list()
        if allowMissing, row.projectID == session.projectID, !rows.contains(where: { $0.id == row.id }) { return }
        try verify(row, in: rows)
        try await api.send("DELETE", Self.path(row.id))
        guard try await !list().contains(where: { $0.id == row.id }) else {
            throw OCError("OpenCode still reports this saved permission.")
        }
    }

    private func verify(_ row: OCSavedPermission, in rows: [OCSavedPermission]) throws {
        guard rows.contains(row) else {
            throw OCError("The saved permission changed. Refresh before editing or revoking it.", status: 409)
        }
        try Task.checkCancellation()
    }

    static func valid(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func path(_ id: String) -> String { "/api/permission/saved/" + OCAPI.segment(id) }
}
