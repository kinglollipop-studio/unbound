import Foundation

extension OCModelClient {
    /// Applies project settings to the selected main conversation, not to any of its tasks.
    /// The two native switches are independent. Every attempt starts from the current session.
    func applyProjectRouting(model: OCModelReference, agent: String?, to expected: OCSession) async throws -> OCSession {
        guard let directory = expected.directory, !directory.isEmpty, expected.isProjectRoutingRoot else {
            throw Self.projectRoutingChanged()
        }
        let sessions = OCSessionClient(api: api)
        func checkScope(_ session: OCSession) throws {
            guard session.id == expected.id, session.directory == directory,
                  session.workspaceID == expected.workspaceID, session.isProjectRoutingRoot else {
                throw Self.projectRoutingChanged()
            }
        }
        func read() async throws -> OCSession {
            let session = try await sessions.session(expected.id)
            try checkScope(session)
            return session
        }
        func catalog(for session: OCSession) async throws -> OCModelCatalog {
            // Stock's public catalog is directory-scoped. It cannot attest to a different workspace's inheritance.
            guard session.workspaceID == nil else {
                throw OCError("OpenCode can't verify the inherited selection for this workspace.")
            }
            return try await self.catalog(directory: directory, includingProviderNames: false)
        }
        func check(_ session: OCSession, against previous: OCSession) throws {
            guard session.projectRoutingModel == previous.projectRoutingModel || session.projectRoutingModel == model,
                  session.agent == previous.agent || (agent != nil && session.agent == agent) else {
                throw Self.projectRoutingChanged()
            }
        }

        var current = try await read()
        try check(current, against: expected)
        var inherited: OCModelCatalog?
        if let agent, current.agent != agent {
            if current.agent == nil { inherited = try await catalog(for: current) }
            if inherited?.defaultAgent?.id != agent {
                let previous = current
                do {
                    current = try await setSessionAgent(agent, session: previous)
                    inherited = nil
                } catch {
                    // With no stored agent, switchAgent can no-op based on the last assistant agent,
                    // even though the next step uses the current location default. Prove which applies.
                    guard Self.canConfirmProjectRouting(error) else { throw error }
                    try Task.checkCancellation()
                    current = try await readProjectRoutingAfterFailure(error, read: read)
                    try check(current, against: previous)
                    inherited = current.agent == nil ? try await catalog(for: current) : nil
                    guard current.agent == agent || inherited?.defaultAgent?.id == agent else { throw error }
                }
                try checkScope(current)
                try check(current, against: previous)
            }
        }

        // Check stored selections before consulting any inherited choices: an explicit model always wins.
        let needsModel: Bool
        if let stored = current.projectRoutingModel {
            needsModel = stored != model
        } else {
            let effective: OCModelCatalog
            if let inherited { effective = inherited }
            else { effective = try await catalog(for: current) }
            inherited = effective
            needsModel = try await inheritedProjectModel(in: current, catalog: effective) != model
        }

        let previous = current
        if needsModel {
            do {
                current = try await setSessionModel(model, session: previous)
            } catch {
                guard Self.canConfirmProjectRouting(error) else { throw error }
                try Task.checkCancellation()
                current = try await readProjectRoutingAfterFailure(error, read: read)
                try check(current, against: previous)
                guard current.projectRoutingModel == model else { throw error }
            }
        } else if inherited != nil {
            // Catalog and history reads can take time. Don't return a row that was changed while we checked them.
            current = try await read()
        }

        try checkScope(current)
        try check(current, against: previous)
        if let agent, current.agent != agent {
            guard current.agent == nil else { throw Self.projectRoutingChanged() }
            if needsModel { inherited = try await catalog(for: current) }
            guard inherited?.defaultAgent?.id == agent else {
                throw OCError("OpenCode hasn't confirmed that starting agent for this conversation yet.")
            }
        }
        return current
    }

    private func inheritedProjectModel(in session: OCSession, catalog: OCModelCatalog) async throws -> OCModelReference? {
        guard session.agent != nil || catalog.defaultAgent != nil else {
            throw OCError("OpenCode hasn't confirmed the default agent for this conversation yet.")
        }
        let agent = if let id = session.agent { catalog.agents.first { $0.id == id } }
            else { catalog.defaultAgent }
        if let preferred = agent?.model, catalog.option(preferred) != nil { return preferred }

        // v2.6.6 considers the newest assistant step, not the last user choice or the last successful reply.
        let client = OCSessionClient(api: api)
        let pageSize = 50
        var cursor: String?
        var seen = Set<String>()
        while true {
            let page = try await client.history(session.id, cursor: cursor, limit: pageSize)
            if let step = page.rows.last(where: { $0.type == "assistant" }) {
                if let previous = OCModelReference(native: step.raw["model"]), catalog.option(previous) != nil {
                    return previous
                }
                break
            }
            if page.rows.count < pageSize { break }
            guard let next = page.next, !next.isEmpty, seen.insert(next).inserted else {
                throw OCError("OpenCode didn't confirm the conversation's recent model.")
            }
            cursor = next
        }
        // A native fallback runs without an explicit effort variant.
        guard let model = catalog.defaultModel, catalog.option(model) != nil else { return nil }
        return model.withVariant(nil)
    }

    private func readProjectRoutingAfterFailure(_ error: any Error, read: () async throws -> OCSession) async throws -> OCSession {
        do { return try await read() }
        catch let scope as OCError where scope.status == 409 { throw scope }
        catch { throw error }
    }

    private static func canConfirmProjectRouting(_ error: any Error) -> Bool {
        error is SessionSelectionUnconfirmed || (error as? OCError)?.status == 409
    }

    private static func projectRoutingChanged() -> OCError {
        OCError("OpenCode changed this conversation or its selection. Refresh before trying again.", status: 409)
    }
}

private extension OCSession {
    var projectRoutingModel: OCModelReference? { OCModelReference(native: model) }

    var isProjectRoutingRoot: Bool {
        isSidebarRoot && raw["time"]["archived"] == .null
            && (raw["location"]["workspaceID"] == .null || workspaceID != nil)
            && (raw["agent"] == .null || agent != nil)
            && (model == .null || projectRoutingModel != nil)
    }
}
