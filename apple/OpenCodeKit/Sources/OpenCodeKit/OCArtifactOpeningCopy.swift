import Foundation

/// Small, device-local copies of files that this paired reader actually opened.
/// The media file owns its temporary file; evicting a copy also releases its disk space.
@MainActor struct OCArtifactOpeningCopy {
    let path: String
    let file: OCMediaFile
    let snapshot: OCPublishedSnapshot?

    private struct Key: Equatable {
        let pairing: UUID
        let publication: String
    }

    private static var recent: [(key: Key, copy: Self)] = []

    static func read(_ item: OCArtifactItem, api: OCAPI) -> Self? {
        guard case .published(let id) = item.source else { return nil }
        return recent.first { $0.key == Key(pairing: api.scopeID, publication: id) }?.copy
    }

    static func forget(_ item: OCArtifactItem, api: OCAPI) {
        guard case .published(let id) = item.source else { return }
        recent.removeAll { $0.key == Key(pairing: api.scopeID, publication: id) }
    }

    func save(_ item: OCArtifactItem, api: OCAPI) {
        guard case .published(let id) = item.source, snapshot?.entry == path,
              let size = try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 2 * 1_024 * 1_024 else { return }
        let key = Key(pairing: api.scopeID, publication: id)
        Self.recent.removeAll { $0.key == key }
        // Only inline bytes in a saved copy are served to its page.
        let bounded = snapshot?.files.values.reduce(0) { $0 + $1.utf8.count } ?? 0
        let copy = bounded <= 2 * 1_024 * 1_024 ? self : Self(path: path, file: file, snapshot: nil)
        Self.recent.insert((key, copy), at: 0)
        if Self.recent.count > 8 { Self.recent.removeLast() }
    }
}
