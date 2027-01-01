import Foundation

struct OCTaskProgress: Equatable, Sendable {
    let checklist: [OCSessionTodo]
    let recentTools: [OCToolCard]
    let lastReply: String?
    let pulls: [OCTaskRowEvidence.Pull]
    let observedModel: OCTaskObservedModel?

    private static let pageLimit = 3

    static func read(_ client: OCSessionClient, session: OCSession) async throws -> Self {
        var cursor: String?
        var seen = Set<String>()
        var checklist: [OCSessionTodo]?
        var recentTools: [OCToolCard] = []
        var lastReply: String?
        var latestAssistants: [OCValue] = []
        var observedModel: OCTaskObservedModel?
        var readsNewestPage = true
        let boundary = session.raw["revert"]["messageID"].string
        var requiresBoundary = boundary != nil
        var scannedPages = 0
        repeat {
            try Task.checkCancellation()
            let page = try await client.history(session.id, cursor: cursor, limit: 100)
            let rows: ArraySlice<OCMessage>
            if requiresBoundary, let index = page.rows.firstIndex(where: { $0.id == boundary }) {
                requiresBoundary = false
                rows = page.rows[..<index]
            } else if requiresBoundary {
                rows = []
            } else {
                rows = page.rows[...]
            }
            // The model comes from the newest assistant step that survives a rewind.
            if readsNewestPage, rows.contains(where: { $0.type == "assistant" }) {
                observedModel = OCTaskObservedModel.latestAssistant(in: Array(rows))
                readsNewestPage = false
            }

            if !requiresBoundary && !rows.isEmpty { scannedPages += 1 }
            if checklist == nil {
                checklist = OCSessionTodo.latest(Array(rows), boundary: nil)
            }
            for message in rows.reversed() where message.type == "assistant" {
                if latestAssistants.count < 4 { latestAssistants.append(message.raw) }
                if latestAssistants.count == 4 && recentTools.count == 5 && lastReply != nil { break }
                if recentTools.count < 5 {
                    recentTools += message.parts.reversed().compactMap(\.tool).prefix(5 - recentTools.count)
                }
                if lastReply == nil {
                    let reply = OCNormalizedReply(message)
                    let words = message.parts.compactMap { reply.words(in: $0) }.reduce(into: "") { text, part in
                        // Normalized text can already carry the break before a split tag payload.
                        if !text.isEmpty, text.last?.isNewline != true, part.first?.isNewline != true { text += "\n\n" }
                        text += part
                    }
                    if !words.isEmpty { lastReply = words }
                }
            }
            let needsDetails = lastReply == nil || (checklist?.isEmpty == true && recentTools.count < 5)
            // Bound polling when a session has no checklist so long histories aren't re-walked.
            guard requiresBoundary || (scannedPages < Self.pageLimit && (checklist == nil || needsDetails)) else { break }
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw OCError("OpenCode repeated a page of task progress.") }
        } while cursor != nil

        if requiresBoundary { throw OCError("The task’s rewind boundary could not be located.") }
        return Self(checklist: checklist ?? [], recentTools: recentTools, lastReply: lastReply,
                    pulls: OCTaskRowEvidence.assistant(latestAssistants).pulls,
                    observedModel: observedModel)
    }
}
