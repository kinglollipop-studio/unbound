import SwiftUI

/// An explicit editor action may wait for final words, but retrying a recording never re-arms it.
@MainActor @Observable
final class OCEditorDictationCommit<Kind> {
    private struct Pending {
        let id = UUID()
        let kind: Kind
        let perform: @MainActor () async -> Void
    }

    private var pending: Pending?
    var kind: Kind? { pending?.kind }

    @discardableResult
    func afterDictation(_ kind: Kind, using dictation: OCDictation,
                        perform: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard pending == nil, dictation.busy else { return nil }
        let action = Pending(kind: kind, perform: perform)
        pending = action
        dictation.send { [weak self, id = action.id] in
            if self?.pending?.id == id { self?.pending = nil }
        }
        return Task { await dictation.settled() }
    }

    func perform() async {
        guard let action = pending else { return }
        pending = nil
        await action.perform()
    }

    func cancel() { pending = nil }
}
