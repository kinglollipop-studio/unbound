/// Only membership changes affect order. Requests are independent of which window is showing,
/// including when the owner hides a session that still needs them.
struct OCWatchSelection: Equatable, Sendable {
    private(set) var ids: [String] = []
    private(set) var selected: String?
    private(set) var requests: Set<String> = []

    var index: Int? { selected.flatMap(ids.firstIndex(of:)) }

    mutating func update(_ incoming: [String], requests: Set<String> = []) {
        let previous = ids
        let members = Set(incoming)
        let newcomers = incoming.filter { !previous.contains($0) }
        ids = previous.filter { members.contains($0) } + newcomers
        self.requests = requests
        guard let selected, let position = previous.firstIndex(of: selected) else {
            self.selected = ids.first
            return
        }
        if !members.contains(selected) {
            self.selected = previous.dropFirst(position + 1).first { members.contains($0) }
                ?? newcomers.first ?? ids.first
        }
    }

    mutating func choose(_ id: String) {
        if ids.contains(id) { selected = id }
    }

    mutating func cycle(_ direction: Int) {
        guard let index, ids.count > 1 else { return }
        selected = ids[(index + (direction < 0 ? ids.count - 1 : 1)) % ids.count]
    }

    /// Before anything is shown, a failed connection must not block every later preview.
    mutating func tryAnother(afterUnavailable unavailable: Set<String>) {
        if let selected, unavailable.contains(selected), let next = ids.first(where: { !unavailable.contains($0) }) {
            self.selected = next
        }
    }
}
