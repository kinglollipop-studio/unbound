import Foundation

/// The owner's own order of channels and projects. It is saved with each conversation, so every device shows the same.
enum OCSidebarOrder {
    /// Room between two rows, so most moves change only the row that moved.
    private static let step = 1024

    static func canArrange(_ row: OCSession) -> Bool {
        row.isSidebarChannel && row.archivedAt == nil && !row.appearance.primary
    }

    static func neighbor(of row: OCSession, by offset: Int, in rows: [OCSession]) -> OCSession? {
        let group = rows.filter { canArrange($0) && $0.appearance.pinned == row.appearance.pinned }
        guard let index = group.firstIndex(where: { $0.id == row.id }),
              group.indices.contains(index + offset) else { return nil }
        return group[index + offset]
    }

    /// The rows after a move. Pinned ones stay on top.
    static func moving(_ id: String, before next: String?, in rows: [OCSession]) -> [OCSession] {
        guard id != next, let moved = rows.first(where: { $0.id == id }) else { return rows }
        var rest = rows.filter { $0.id != id }
        rest.insert(moved, at: next.flatMap { next in rest.firstIndex { $0.id == next } } ?? rest.endIndex)
        return rest.filter(\.appearance.pinned) + rest.filter { !$0.appearance.pinned }
    }

    /// The numbers to save so that the server gives the rows back like this.
    static func changes(_ rows: [OCSession], moved id: String) -> [String: Int] {
        guard let moved = rows.first(where: { $0.id == id }), canArrange(moved) else { return [:] }
        let group = rows.filter { canArrange($0) && $0.appearance.pinned == moved.appearance.pinned }
        let orders = group.map(\.appearance.order)
        guard !rising(orders), let at = group.firstIndex(where: { $0.id == id }) else { return [:] }
        let before = at > 0 ? orders[at - 1] : nil
        let after = at + 1 < orders.count ? orders[at + 1] : nil
        let safe = -(1 << 40)...(1 << 40)
        if orders.allSatisfy(safe.contains), rising(orders.enumerated().filter { $0.offset != at }.map(\.element)) {
            switch (before, after) {
            case let (low?, high?) where high - low > 1: return [id: low + (high - low) / 2]
            case let (low?, nil): return [id: low + step]
            case let (nil, high?): return [id: high - step]
            default: break
            }
        }
        // Rows without an order of their own, or no room between two: number them all once.
        return Dictionary(uniqueKeysWithValues: group.enumerated().map { ($0.element.id, ($0.offset + 1) * step) })
            .filter { id, order in group.first { $0.id == id }?.appearance.order != order }
    }

    /// Shows the order just chosen until the server has it.
    static func show(_ rows: [OCSession], as ids: [String]?) -> [OCSession] {
        guard let ids else { return rows }
        let places = Dictionary(ids.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var chosen = rows.filter { places[$0.id] != nil }.sorted { places[$0.id, default: 0] < places[$1.id, default: 0] }
        return rows.map { places[$0.id] == nil ? $0 : chosen.removeFirst() }
    }

    private static func rising(_ orders: [Int]) -> Bool { zip(orders, orders.dropFirst()).allSatisfy(<) }
}

extension OCWorkspace {
    /// Saves only the order and keeps everything else that is saved with each conversation.
    func arrange(_ orders: [String: Int]) async throws {
        var failure: (any Error)?
        for (id, order) in orders {
            await OCMetadataWrites.shared.begin(id)
            do {
                let current = try await client.session(id)
                var look = current.appearance
                look.order = order
                try await api.send("PATCH", "/api/session/" + OCAPI.segment(id),
                                   body: ["metadata": look.metadata(merging: current.raw["metadata"])])
            } catch { failure = failure ?? error }
            await OCMetadataWrites.shared.end(id)
        }
        await refresh()
        if let failure { throw failure }
    }
}
