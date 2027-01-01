extension OCWorkspace {
    func style(_ session: OCSession, as style: OCSidebarPresentation, confirmed: ((OCSession) -> Void)? = nil) async throws {
        guard session.isSidebarRoot, style.primary == session.appearance.primary else {
            throw OCError("Only a channel can be customized.")
        }
        let id = session.id
        await OCMetadataWrites.shared.begin(id)
        defer { Task { await OCMetadataWrites.shared.end(id) } }
        let current = try await client.session(id)
        guard current.id == id, current.appearance == session.appearance else {
            await refresh()
            throw OCError("This channel changed. Review it before saving again.")
        }
        try await update(current, fields:["metadata":style.metadata(merging:current.raw["metadata"])], confirmed: confirmed)
    }
}
