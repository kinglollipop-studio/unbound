import Foundation

/// The model order OpenCode 2.7.0 uses for a session step. The composer and
/// the task marks both read it here so they cannot drift apart.
enum OCSessionModelResolution {
    /// The session's agent model in this project, including the project's default agent.
    static func agentModel(in catalog: OCModelCatalog, for session: OCSession) -> OCModelReference? {
        let agent = if let id = session.agent { catalog.agents.first { $0.id == id } } else { catalog.defaultAgent }
        guard let assigned = agent?.model, catalog.option(assigned) != nil else { return nil }
        return assigned
    }

    /// The same order the composer shows: the chat's own model, its agent's
    /// model, the latest assistant step when history is current, then the
    /// folder's default only when a complete history proves there was no step.
    static func using(session: OCSession, catalog: OCModelCatalog?, rows: [OCMessage],
                      historyIsCurrent: Bool, historyMayBeIncomplete: Bool) -> OCModelReference? {
        if let stored = OCModelReference(native: session.model) { return stored }
        guard let catalog else { return nil }
        if let agent = agentModel(in: catalog, for: session) { return agent }
        return inheritedChoice(in: catalog, rows: rows, historyIsCurrent: historyIsCurrent,
                               historyMayBeIncomplete: historyMayBeIncomplete)?.reference
    }

    static func inheritedChoice(in catalog: OCModelCatalog, rows: [OCMessage],
                                historyIsCurrent: Bool, historyMayBeIncomplete: Bool) -> OCModelDefault? {
        guard historyIsCurrent else { return nil }
        if let step = rows.last(where: { $0.type == "assistant" }) {
            guard let previous = OCModelReference(native: step.raw["model"]),
                  let option = catalog.option(previous), option.allows(previous) else { return nil }
            var named = previous.native
            named["name"] = .string(option.name)
            return OCModelDefault(native: named)
        }
        guard !historyMayBeIncomplete, let fallback = catalog.nativeDefault,
              catalog.option(fallback.reference)?.allows(fallback.reference) == true else { return nil }
        return fallback
    }

    /// A task mark keeps a known actual model ahead of changing defaults. When
    /// nothing ran yet, it uses OpenCode's agent and folder/server fallback.
    static func taskModel(session: OCSession, catalog: OCModelCatalog?, observed: OCModelReference?) -> OCModelReference? {
        if let stored = OCModelReference(native: session.model) { return stored }
        if let observed { return observed }
        guard let catalog else { return nil }
        if let agent = agentModel(in: catalog, for: session) { return agent }
        guard let fallback = catalog.nativeDefault?.reference,
              catalog.option(fallback)?.allows(fallback) == true else { return nil }
        return fallback
    }
}
