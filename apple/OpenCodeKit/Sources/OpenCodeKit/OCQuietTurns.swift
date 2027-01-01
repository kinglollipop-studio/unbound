/// A successful, background-only ending. UI pins and deletion masks choose the
/// disclosure anchor later; neither can change who the native turn was for.
struct OCQuietTurn {
    struct Part {
        let id: String
        let offset: Int
        let text: String
    }

    struct Reply {
        // Nil slots preserve native offsets, including reasoning and tools.
        let words: [Part?]
        let preambleEnd: Int

        var preamble: ArraySlice<Part?> { words.prefix(preambleEnd) }
    }

    struct Row {
        let id: String
        let reply: Reply?
        var assistant: Bool { reply != nil }
    }

    let openingAnchor: String?
    // Starts after the last independent reply, if any. Ends with the final reply.
    let rows: [Row]

    func addAnchors(to anchors: inout [String: String], barriers: Set<String>, removed: Set<String>) {
        guard let final = rows.last, !removed.contains(final.id), !barriers.contains(final.id) else { return }
        let boundary = rows.dropLast().lastIndex { barriers.contains($0.id) || removed.contains($0.id) }
        let anchor = boundary == nil ? openingAnchor ?? final.id : final.id
        for row in rows[(boundary.map { $0 + 1 } ?? rows.startIndex)...] where row.assistant {
            anchors[row.id] = anchor
        }
    }
}

struct OCQuietTurns {
    private let turns: [OCQuietTurn]
    private let unpinnedAnchors: [String: String]
    private let prose: [String: OCQuietTurn.Reply]
    let replyIDs: Set<String>

    init(_ turns: [OCQuietTurn]) {
        self.turns = turns
        var anchors: [String: String] = [:]
        var prose: [String: OCQuietTurn.Reply] = [:]
        for turn in turns {
            turn.addAnchors(to: &anchors, barriers: [], removed: [])
            for row in turn.rows { prose[row.id] = row.reply }
        }
        unpinnedAnchors = anchors
        self.prose = prose
        replyIDs = Set(anchors.keys)
    }

    init(in rows: [OCMessage], hasEarlier: Bool = false, gaps: Set<String> = []) {
        var index = OCQuietTurnIndex()
        self = index.refresh(in: rows, hasEarlier: hasEarlier, gaps: gaps)
    }

    func reply(in id: String) -> OCQuietTurn.Reply? { prose[id] }

    func endsQuietTurn(_ id: String) -> Bool { turns.contains { $0.rows.last?.id == id } }

    func anchors(barriers: Set<String> = [], removed: Set<String> = []) -> [String: String] {
        guard !barriers.isEmpty || !removed.isEmpty else { return unpinnedAnchors }
        var anchors: [String: String] = [:]
        for turn in turns { turn.addAnchors(to: &anchors, barriers: barriers, removed: removed) }
        return anchors
    }
}

/// Refresh on reconciled native history, not from each renderer. The idle ID
/// locates a cached answer; the rows and continuity prove it is still valid.
struct OCQuietTurnIndex {
    private struct Receipt {
        let rows: [OCMessage]
        let knownStart: Bool
        let quiet: OCQuietTurn?
    }

    private var receipts: [String: Receipt] = [:]
    private(set) var classifications = 0
    private(set) var scans = 0

    mutating func refresh(in rows: [OCMessage], hasEarlier: Bool = false, gaps: Set<String> = []) -> OCQuietTurns {
        scans &+= 1
        guard let end = rows.lastIndex(where: { $0.type == "idle" }) else {
            receipts.removeAll()
            return OCQuietTurns([])
        }
        var next: [String: Receipt] = [:]
        var quiet: [OCQuietTurn] = []
        var knownStart = !hasEarlier
        var start = rows.startIndex
        for index in rows[...end].indices {
            let row = rows[index]
            if gaps.contains(row.id) {
                start = index
                knownStart = false
            }
            guard row.type == "idle" else { continue }
            let turn = rows[start...index]
            let receipt: Receipt
            if let cached = receipts[row.id], cached.knownStart == knownStart, cached.rows.elementsEqual(turn) {
                receipt = cached
            } else {
                classifications &+= 1
                receipt = Receipt(rows: Array(turn), knownStart: knownStart,
                                  quiet: knownStart && row.outcome == "succeeded"
                                    ? OCInternalMessages.quietTurn(in: turn.dropLast()) : nil)
            }
            next[row.id] = receipt
            if let ending = receipt.quiet { quiet.append(ending) }
            start = index + 1
            knownStart = true
        }
        receipts = next
        return OCQuietTurns(quiet)
    }
}
