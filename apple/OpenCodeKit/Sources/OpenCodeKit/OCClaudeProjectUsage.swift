import Foundation

/// Projects are attributed only from snapshots the normal chat model picker
/// already read. This path never prepares a location or fetches a model there.
enum OCClaudeProjectUsage {
    static func projects(_ sessions: [OCSession], projectIDs: Set<String>, catalogs: [String: OCModelCatalog]) -> [String: [String]] {
        var attributed: [String: [String]] = [:]
        for session in OCSidebarSections.projects(in: sessions, catalog: projectIDs) {
            guard session.archivedAt == nil, session.workspaceID == nil, let directory = session.directory,
                  let catalog = catalogs[directory], let account = account(of: session, catalog: catalog) else { continue }
            attributed[account, default: []].append(session.sidebarTitle)
        }
        return attributed
    }

    private static func account(of session: OCSession, catalog: OCModelCatalog) -> String? {
        let model: OCModelReference?
        if session.model != .null {
            model = OCModelReference(native: session.model)
        } else {
            let agent = if let id = session.agent { catalog.agents.first(where: { $0.id == id }) }
                else { catalog.defaultAgent }
            // A server default doesn't prove what an established session will use.
            model = agent?.model
        }
        guard let model else { return nil }
        let matches = catalog.models.filter { $0.allows(model) }
        guard matches.count == 1 else { return nil }
        return matches.first?.claudeAccountPins[model.variant ?? ""]
    }
}
