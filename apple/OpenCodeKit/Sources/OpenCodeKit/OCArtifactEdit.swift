import SwiftUI

/// A change to an artifact itself that needs a word from the owner first.
enum OCArtifactEdit: Identifiable {
    case rename(OCArtifactItem)
    case delete(OCArtifactItem)

    var id: String {
        switch self {
        case .rename(let item): "rename." + item.pinID
        case .delete(let item): "delete." + item.pinID
        }
    }
}

extension OCArtifactLibrary {
    /// Every file of a published artifact as text, which is the only form OpenCode takes one in.
    func textFiles(_ item: OCArtifactItem) async throws -> (entry: String, files: [String: String]) {
        let payload = try await publishedContent(item)["data"]
        let snapshot = OCPublishedSnapshot(payload)
        guard let entry = snapshot.entry else { throw OCError("OpenCode did not return the artifact files.") }
        var files = snapshot.files
        // OpenCode leaves the larger files out of its answer. The rest of them can be read one by one.
        for path in snapshot.omitted.keys.sorted() {
            guard payload["info"]["provider"].string == "local",
                  let text = String(data: try await data(item, path: path), encoding: .utf8) else {
                throw OCError("This has pictures or other files that Unbound can’t change yet.")
            }
            files[path] = text
        }
        return (entry, files)
    }

    func rename(_ item: OCArtifactItem, to title: String) async throws {
        guard case .published(let id) = item.source else { return }
        // OpenCode replaces the whole artifact, so its files go along unchanged. They have to be the ones it has now,
        // or the new name would undo what the agent changed while they were read.
        var before = OCPublishedSnapshot(try await publishedContent(item)["data"]), current = try await textFiles(item), tries = 1
        while case let now = OCPublishedSnapshot(try await publishedContent(item)["data"]), now != before {
            guard tries < 3 else { throw OCError("The agent is still changing this. Try again in a moment.") }
            (before, current, tries) = (now, try await textFiles(item), tries + 1)
        }
        try await api.send("PATCH", Self.publishedPath + "/" + OCAPI.segment(id), body: [
            "title": .string(title), "entry": .string(current.entry),
            "files": .object(current.files.mapValues(OCValue.string)),
        ])
    }

    func delete(_ item: OCArtifactItem) async throws {
        guard case .published(let id) = item.source else { return }
        // The public page goes first. Once the artifact is gone, nothing would lead to it.
        let location: OCValue
        do { location = try await publishedContent(id)["location"] }
        catch let error as OCError where error.artifactMissing { return }
        guard let directory = location["directory"].string else { throw OCError("OpenCode did not return the artifact location.") }
        let named = try await OCNamedLinksAPI.forArtifact(item, library: self)
        if let named {
            guard named.scope.directory == directory else { throw OCNamedLinksAPI.unverified }
            if let share = try await named.read().share {
                try await named.stop(version: share.version)
            }
        }
        for copy in try await publicCopies(of: id, directory: directory) { try await remove(copy.id) }
        if let named, try await named.read().share != nil { throw OCNamedLinksAPI.unverified }
        try await remove(id)
    }

    func remove(_ id: String) async throws {
        do { try await api.send("DELETE", Self.publishedPath + "/" + OCAPI.segment(id)) }
        catch let error as OCError where error.artifactMissing { return }
    }
}

/// The menu items that change an artifact. Files in a project belong to the project, so they have none.
struct OCArtifactEditItems: View {
    let item: OCArtifactItem
    @Binding var edit: OCArtifactEdit?

    var body: some View {
        if !item.isWorkspaceFile {
            Button("Rename", systemImage: "pencil") { edit = .rename(item) }
                .accessibilityIdentifier("artifacts.rename")
            Button("Delete…", systemImage: "trash", role: .destructive) { edit = .delete(item) }
                .accessibilityIdentifier("artifacts.delete")
        }
    }
}

/// Asks for the new name, or whether to delete, and then does it.
struct OCArtifactEditing: ViewModifier {
    let library: OCArtifactLibrary
    @Binding var edit: OCArtifactEdit?
    /// Called with the new title, or with nothing once the artifact is gone.
    let done: (OCArtifactItem, String?) -> Void
    @State private var title = ""
    @State private var problem: String?

    private var renaming: OCArtifactItem? { if case .rename(let item) = edit { item } else { nil } }
    private var deleting: OCArtifactItem? { if case .delete(let item) = edit { item } else { nil } }

    func body(content: Content) -> some View {
        content
            .onChange(of: edit?.id) { if let renaming { title = renaming.title } }
            .alert("Rename", isPresented: shown(renaming != nil), presenting: renaming) { item in
                TextField("Name", text: $title)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, name != item.title else { return }
                    run(item, name) { try await library.rename(item, to: name) }
                }
            }
            .confirmationDialog("Delete “\(deleting?.title ?? "")”?", isPresented: shown(deleting != nil),
                                titleVisibility: .visible, presenting: deleting) { item in
                Button("Delete", role: .destructive) { run(item, nil) { try await library.delete(item) } }
            } message: { _ in
                Text("It goes away on all your devices and can’t be brought back. A public link to it stops working. The chat stays.")
            }
            .alert("That didn’t work", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
                Button("OK") {}
            } message: { Text(verbatim: problem ?? "") }
    }

    private func shown(_ value: Bool) -> Binding<Bool> {
        Binding { value } set: { if !$0 { edit = nil } }
    }

    private func run(_ item: OCArtifactItem, _ name: String?, _ change: @escaping () async throws -> Void) {
        Task {
            do {
                try await change()
                done(item, name)
            } catch { problem = OCServerSelection.explain(error) }
        }
    }
}
