import Foundation

enum OCInternalMessages {
    /// A transport envelope proves this input came from another session.
    /// It does not establish the audience of any later assistant reply.
    static func isHandoff(_ row: OCMessage) -> Bool {
        guard row.type == "user", !OCMessage.sentByOwner(row.raw) else { return false }
        let metadata = OCMessage.metadata(row.raw)
        let role = metadata["unbound.from"]
        if role != .null {
            guard role["kind"] == "agent", let sender = role["sessionID"].string, !sender.isEmpty else { return false }
            // Conflicting provenance is not enough to fold or suppress.
            if let native = metadata["sessionOrigin"]["sessionID"].string, native != sender { return false }
            return true
        }
        return metadata["sessionOrigin"]["sessionID"].string?.isEmpty == false
    }

    static func isInternalInput(_ row: OCMessage) -> Bool {
        guard row.type == "user", !OCMessage.sentByOwner(row.raw) else { return false }
        // The sender label can identify an agent without proving a specific
        // handoff. It must not turn the agent's input into an owner's request.
        return OCMessage.agentOrigin(row.raw) != nil || OCMessage.metadata(row.raw)["source"] == "unbound-check"
    }

    static func openAssistant(in rows: [OCMessage]) -> OCMessage? {
        guard let row = replyBoundary(in: rows), row.type == "assistant",
              row.finish == nil, row.raw["time"]["completed"] == .null,
              row.raw["error"] == .null else { return nil }
        return row
    }

    static func replyBoundary(in rows: [OCMessage]) -> OCMessage? {
        rows.last { $0.type == "assistant" || $0.type == "idle" || ownerInput($0) }
    }

    static func ownerInput(_ row: OCMessage) -> Bool {
        if row.type == "user" {
            return !isInternalInput(row)
        }
        return row.type == "synthetic" && (OCMessage.sentByOwner(row.raw) || row.isOwnerAnswerReaction)
    }

    /// A task receipt or edit is anchored to a message without making it a
    /// separate coordinator row. Visible cards and deliveries are kept by the caller.
    static func keepsMetadata(on row: OCMessage, updated: Bool, reacted: Bool, linked: Bool, coordinator: Bool) -> Bool {
        (updated || reacted || linked) && (!coordinator || !isHandoff(row))
    }

    struct Note: Equatable {
        let id: String
        let sourceMessage: String
        let text: String
        let position: Int
        var offset = 0
        var handoff: String? = nil
    }

    struct TaskLink: Identifiable {
        let partID: String
        let offset: Int
        let task: OCSession
        let receipt: OCToolCard?
        var id: String { partID + ":" + task.id }
    }

    struct TaskEntry {
        let position: Int
        let link: TaskLink
    }

    struct Inspection: Identifiable {
        let id: String
        let pictures: [OCMessageAttachment]
        let position: Int
    }

    struct EarlierVersion {
        let edit: OCCorrection.DisplayEdit
        var chain: Set<String>
    }

    struct Item: Identifiable {
        let first: OCMessage
        var rest: [OCMessage] = []
        var notesByMessage: [String: [Note]] = [:]
        var inspections: [Inspection] = []
        var taskEntries: [TaskEntry] = []
        var positions: [String: Int] = [:]
        var gap: String?
        var compact = false
        var showsMessage = true
        var correction: OCMessage?
        var correctionIDs: Set<String> = []
        var edited = false
        var movedCorrection = false
        /// An original outside the loaded window, verified as far as the available history goes.
        var earlierVersion: EarlierVersion?
        var id: String { first.id }
        var messages: [OCMessage] { [first] + rest }
        /// Keep native item identity, positions and accessories even when its user bubble has newer words.
        var displayedMessage: OCMessage? { showsMessage && !movedCorrection ? correction ?? first : nil }
        var notes: [Note] { messages.flatMap { notesByMessage[$0.id] ?? [] } }
        var taskCount: Int { Set(taskEntries.map(\.link.task.id)).count }

        func isOpen(in expanded: Set<String>) -> Bool {
            expanded.contains(id) || rest.contains { expanded.contains($0.id) }
        }
    }

    static func disclosureTitle(updates: Int, tasks: Int) -> String {
        let updatesTitle = updates == 1 ? String(localized: "1 update") : String(localized: "\(updates) updates")
        let tasksTitle = tasks == 1 ? String(localized: "1 task") : String(localized: "\(tasks) tasks")
        if tasks == 0 { return updatesTitle }
        if updates == 0 { return tasksTitle }
        return String(localized: "\(updatesTitle) · \(tasksTitle)")
    }

    static func items(in rows: [OCMessage], shown: Set<String>, keeping: Set<String> = [],
                      preserving: Set<String> = [], unreadAnchor: String? = nil, coordinator: Bool = true,
                      hasEarlier: Bool = false, quotedParts: Set<String> = []) -> [Item] {
        project(in: rows, shown: shown, keeping: keeping, preserving: preserving, unreadAnchor: unreadAnchor,
                coordinator: coordinator, hasEarlier: hasEarlier, quotedParts: quotedParts).items
    }

    struct Projection {
        let items: [Item]
        let heldReply: String?
        let foldedWatchedHandoff: Set<String>
        fileprivate let pendingWatchedHandoff: Set<String>

        func watchedHandoffParts(visibleTail: OCMessage?) -> Set<String> {
            guard let visibleTail, visibleTail.type == "assistant" else { return pendingWatchedHandoff }
            return pendingWatchedHandoff.union(visibleTail.parts.compactMap { part in
                visibleTail.words(in: part) == nil ? nil : part.id
            })
        }
    }

    static func project(in rows: [OCMessage], shown: Set<String>, keeping: Set<String> = [],
                        preserving: Set<String> = [], unreadAnchor: String? = nil, coordinator: Bool = true,
                        quietTurns: OCQuietTurns? = nil, removed: Set<String> = [],
                        hasEarlier: Bool = false, liveStep: String? = nil, releasedParts: Set<String> = [],
                        gaps: [String: String] = [:], watchingHandoff: Set<String> = [], correctionHistory: [OCMessage]? = nil,
                        quotedParts: Set<String> = [], quotedRows: Set<String> = [],
                        taskLinks: (OCMessage) -> [TaskLink] = { _ in [] }) -> Projection {
        let anchored = unreadAnchor.map { Set([$0]) } ?? []
        let turns = quietTurns ?? OCQuietTurns(in: rows, hasEarlier: hasEarlier, gaps: Set(gaps.keys))
        var notes = coordinator ? workingNotes(in: rows, shown: shown, keeping: keeping.union(anchored).subtracting(quotedRows),
                                                keepingOutgoing: keeping.subtracting(quotedRows), preserving: preserving,
                                                hasEarlier: hasEarlier, liveStep: liveStep,
                                                releasedParts: releasedParts, gaps: Set(gaps.keys),
                                                watchingHandoff: watchingHandoff, quietTurns: turns) : WorkingNotes()
        let quiet = turns.anchors(barriers: keeping.union(anchored).union(preserving), removed: removed)
        for (position, row) in rows.enumerated() where shown.contains(row.id) {
            guard let anchor = quiet[row.id], let reply = turns.reply(in: row.id) else { continue }
            for entry in reply.preamble {
                guard let part = entry, !releasedParts.contains(part.id), !notes.failedHandoffWords.contains(part.id),
                      notes.hidden[row.id]?.contains(part.id) != true else { continue }
                notes.attached[anchor, default: []].append(Note(id: part.id, sourceMessage: row.id, text: part.text,
                                                               position: position, offset: part.offset))
                notes.hidden[row.id, default: []].insert(part.id)
            }
        }
        var items: [Item] = []
        var adjoining = false
        var gap: String?
        for (position, original) in rows.enumerated() {
            if let boundary = gaps[original.id] {
                adjoining = false
                gap = boundary
            }
            let attached = notes.attached[original.id] ?? []
            let quietDisclosure = original.type == "assistant" && attached.contains { $0.handoff == nil }
            var row = original
            var showsMessage = shown.contains(row.id)
            if let hidden = notes.hidden[original.id] {
                // Keep native part indices for tasks, reactions, attachments and Copy.
                row = original.replacingTextContent(original.parts.map { hidden.contains($0.id) ? .null : $0.raw })
                // A quoted part that became a note is shown in that disclosure, not as an empty kept row.
                let quotedElsewhere = !quotedParts.isDisjoint(with: hidden)
                showsMessage = showsMessage && (row.hasConversationContent || preserving.contains(row.id) ||
                    (keeping.contains(row.id) && !quotedElsewhere) || anchored.contains(row.id) ||
                    (row.type == "assistant" && attached.contains { $0.handoff != nil }))
            }
            let inspections = shown.contains(row.id) ? row.inspections.map {
                Inspection(id: $0.id, pictures: $0.pictures, position: position)
            } : []
            if !inspections.isEmpty {
                showsMessage = row.hasConversationContent || preserving.contains(row.id) ||
                    keeping.contains(row.id) || anchored.contains(row.id) || attached.contains { $0.handoff != nil }
            }
            // A native task anchor keeps the order and links, even when the
            // row only rendered a caption. Visible words and pinned content
            // keep the caption with its message rather than moving it here.
            let tasks: [TaskEntry] = if coordinator, showsMessage, preserving.contains(row.id),
                !keeping.contains(row.id), !anchored.contains(row.id), row.type == "assistant",
                !row.hasConversationContent, !row.parts.contains(where: {
                    $0.type == "tool" && ($0.raw["name"] == "question" || $0.raw["state"]["status"] == "error")
                }) {
                taskLinks(row).map { TaskEntry(position: position, link: $0) }
            } else { [] }
            let unseenReport = coordinator && !showsMessage && isWorkerReport(row)
            guard showsMessage || !attached.isEmpty || !inspections.isEmpty || unseenReport else {
                if separatesGroup(row) { adjoining = false }
                continue
            }
            let inline = row.type == "assistant"
            let fold = !keeping.contains(row.id) && !anchored.contains(row.id) && (!tasks.isEmpty || isPlainHandoff(row) || unseenReport ||
                (!attached.isEmpty && !inline && (!showsMessage || row.type == "user")) ||
                (!inspections.isEmpty && !showsMessage && !separatesGroup(row)))
            if fold, adjoining {
                items[items.count - 1].rest.append(row)
                items[items.count - 1].positions[row.id] = position
                items[items.count - 1].inspections.append(contentsOf: inspections)
                items[items.count - 1].taskEntries.append(contentsOf: tasks)
                if !attached.isEmpty { items[items.count - 1].notesByMessage[row.id] = attached }
            } else {
                items.append(Item(first: row, notesByMessage: attached.isEmpty ? [:] : [row.id: attached],
                                  inspections: inspections, taskEntries: tasks, positions: fold || !attached.isEmpty ? [row.id: position] : [:], gap: gap,
                                  compact: fold || !inspections.isEmpty || (!inline && !attached.isEmpty),
                                  showsMessage: showsMessage && !fold))
            }
            gap = nil
            adjoining = fold
            if quietDisclosure { items[items.count - 1].compact = true }
        }
        placeCorrections(in: &items, history: correctionHistory ?? rows, keeping: keeping.union(preserving).union(anchored))
        return Projection(items: items, heldReply: notes.heldReply, foldedWatchedHandoff: notes.foldedWatchedHandoff,
                          pendingWatchedHandoff: notes.pendingWatchedHandoff)
    }

    private static func placeCorrections(in items: inout [Item], history: [OCMessage], keeping: Set<String>) {
        guard items.contains(where: { $0.showsMessage && $0.first.type == "user" && OCCorrection.replaced(by: $0.first.raw) != nil })
        else { return }
        let slots = Dictionary(items.indices.compactMap { i -> (String, Int)? in
            let item = items[i]
            return item.showsMessage && item.first.type == "user" ? (item.id, i) : nil
        }, uniquingKeysWith: { first, _ in first })
        var anchors: [String: Int] = [:]
        var outside: [String: EarlierVersion] = [:]
        var earlier: [String: OCMessage] = [:]
        for row in history where row.type == "user" && !isInternalInput(row) && OCMessage.agentOrigin(row.raw) == nil {
            defer { earlier[row.id] = row }
            guard let edit = OCCorrection.displayEdit(row) else { continue }
            let index = slots[row.id]
            guard let original = earlier[edit.target] else {
                // Without a loaded original there's no basis to move the bubble.
                let unresolved = EarlierVersion(edit: edit, chain: [row.id])
                outside[row.id] = unresolved
                if let index {
                    items[index].edited = true
                    items[index].earlierVersion = unresolved
                }
                continue
            }
            guard let words = original.ownText, edit.matches(words) else { continue }
            var prior = outside[original.id]
            prior?.chain.insert(row.id)
            outside[row.id] = prior
            guard let anchor = anchors[original.id] ?? slots[original.id] else {
                if let index {
                    items[index].edited = true
                    items[index].earlierVersion = prior
                }
                continue
            }
            // A deleted intermediate version still proves ancestry, but can never supply displayed words.
            anchors[row.id] = anchor
            guard let index else { continue }
            items[anchor].correction = row
            items[anchor].correctionIDs.insert(row.id)
            items[anchor].edited = true
            items[index].movedCorrection = true
        }
        items.removeAll { item in
            item.movedCorrection && item.gap == nil && !item.compact && !keeping.contains(item.id)
        }
    }

    /// Native audience and terminal content, independent of delivery time.
    /// Folding additionally requires a successful idle receipt.
    static func quietTurn(in turn: ArraySlice<OCMessage>) -> OCQuietTurn? {
        guard let last = turn.lastIndex(where: { $0.type == "assistant" }),
              let first = turn[..<last].firstIndex(where: { row in
                  switch row.type {
                  case "user", "assistant": true
                  case "synthetic": !isContext(OCMessage.metadata(row.raw)["source"].string)
                  default: false
                  }
              }), isInternalWake(turn[first]) else { return nil }
        let final = turn[last]
        let finalParts = final.parts
        guard final.finish == "stop", finalParts.allSatisfy({ OCMessagePart.quietSource($0.raw) != nil }) else { return nil }
        let terminal = OCNormalizedReply(final)
        guard terminal.hasCanonicalQuietSuffix, !turn.contains(where: keepsQuietReplyVisible) else { return nil }

        // Working steps can join the last reply, but never move prose above
        // an independent reply. View-specific anchors can narrow it further.
        let boundary = turn[first..<last].lastIndex { $0.type == "assistant" && $0.finish != "tool-calls" }
        let opening = turn[first]
        let plainSource = opening.type == "synthetic" || isPlainHandoff(opening)
        return OCQuietTurn(openingAnchor: boundary == nil && plainSource ? opening.id : nil,
                           rows: turn[(boundary.map { $0 + 1 } ?? first)...last].map {
                               guard $0.type == "assistant" else { return .init(id: $0.id, reply: nil) }
                               let isFinal = $0.id == final.id
                               let parts = isFinal ? finalParts : $0.parts
                               let normalized = isFinal ? terminal : OCNormalizedReply($0)
                               let preambleEnd = $0.finish == "tool-calls" ? parts.lastIndex(where: called) ?? 0 : parts.count
                               let words = parts.enumerated().map { offset, part in
                                   normalized.words(in: part).map { OCQuietTurn.Part(id: part.id, offset: offset, text: $0) }
                               }
                               return .init(id: $0.id, reply: .init(words: words, preambleEnd: preambleEnd))
                           })
    }

    private static func isInternalWake(_ row: OCMessage) -> Bool {
        let metadata = OCMessage.metadata(row.raw)
        return switch row.type {
        case "user": isHandoff(row) || metadata["source"] == "unbound-check" && !OCMessage.sentByOwner(row.raw)
        case "synthetic": isBackground(metadata)
        default: false
        }
    }

    /// These wakes protect the turn's prose, including earlier words before a tool.
    private static func protectsReportReply(_ row: OCMessage) -> Bool {
        guard row.type == "synthetic" else { return false }
        let metadata = OCMessage.metadata(row.raw)
        switch metadata["source"].string {
        case "unbound-updates": return metadata["unbound.repliesTo"].array.isEmpty
        case "unbound-result-return", "unbound-wrap-up", "unbound-earlier": return true
        case "subagent": return metadata["state"] == "error" || metadata["state"] == "cancelled"
        default: return false
        }
    }

    private static func keepsQuietReplyVisible(_ row: OCMessage) -> Bool {
        if ownerInput(row) || (row.type == "user" && !isInternalWake(row)) ||
            row.type == "compaction" || OCMadeMediaNotice(row) != nil || protectsReportReply(row) { return true }
        if row.type == "synthetic" {
            return !isInternalWake(row) && !isContext(OCMessage.metadata(row.raw)["source"].string)
        }
        guard row.type == "assistant" else { return false }
        return row.raw["error"] != .null || row.retryAttempt != nil || row.hasConversationToolFiles || row.parts.contains {
            $0.type == "tool" && ($0.tool?.name == "question" || $0.tool?.status != "completed" || keepsArtifactReplyVisible($0.raw))
        }
    }

    /// The native receipt is also available on Watch; no view or artifact
    /// publication ID is needed to protect the question that follows it.
    private static func keepsArtifactReplyVisible(_ part: OCValue) -> Bool {
        func isEdit(_ name: String?, status: OCValue) -> Bool {
            guard status == "completed", let name else { return false }
            let action = name.hasPrefix("opencode_") || name.hasPrefix("opencode.") ? name.dropFirst("opencode_".count) : name[...]
            return action == "artifact_create" || action == "artifact_update"
        }
        let state = part["state"]
        let name = part["name"].string
        if isEdit(name, status: state["status"]) { return true }
        return name == "execute" && state["metadata"]["toolCalls"].array.contains {
            isEdit($0["tool"].string, status: $0["status"])
        }
    }

    /// Tool-only and quiet turns add no visible separator. Decision receipts
    /// and even an owner input without prose must stay outside the disclosure.
    private static func separatesGroup(_ row: OCMessage) -> Bool {
        switch row.type {
        case "user": return !isInternalInput(row)
        case "assistant": return row.parts.contains { $0.isAnsweredQuestion || $0.isNativeMockupQuestion }
        case "synthetic":
            return OCMessage.sentByOwner(row.raw) ||
                row.isOwnerAnswerReaction
        default: return false
        }
    }

    static func isWorkerReport(_ row: OCMessage) -> Bool {
        guard row.type == "synthetic", !OCMessage.sentByOwner(row.raw) else { return false }
        let metadata = OCMessage.metadata(row.raw)
        return metadata["source"] == "subagent" &&
            metadata["childID"].string?.isEmpty == false && backgroundText(row)?.isEmpty == false
    }

    /// Drive posts this warning for the owner, not as a working note for an agent.
    static func driveUploadNotice(_ row: OCMessage) -> String? {
        guard row.type == "synthetic", OCMessage.metadata(row.raw)["source"] == "unbound.drive",
              let text = row.text, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return text
    }

    static func pendingWords(in rows: [OCMessage], liveStep: String?, hasEarlier: Bool, gaps: Set<String> = []) -> Set<String> {
        guard let liveStep else { return [] }
        return workingNotes(in: rows, shown: [liveStep], keeping: [], keepingOutgoing: [], preserving: [],
                            hasEarlier: hasEarlier, liveStep: liveStep, releasedParts: [], gaps: gaps).heldParts
    }

    private struct WorkingNotes {
        var attached: [String: [Note]] = [:]
        var hidden: [String: Set<String>] = [:]
        var heldReply: String?
        var heldParts = Set<String>()
        var foldedWatchedHandoff = Set<String>()
        var pendingWatchedHandoff = Set<String>()
        var failedHandoffWords = Set<String>()
    }

    private static func workingNotes(in rows: [OCMessage], shown: Set<String>, keeping: Set<String>,
                                     keepingOutgoing: Set<String>, preserving: Set<String>, hasEarlier: Bool,
                                     liveStep: String?, releasedParts: Set<String>, gaps: Set<String> = [],
                                     watchingHandoff: Set<String> = [], quietTurns: OCQuietTurns? = nil) -> WorkingNotes {
        var result = WorkingNotes()
        var knownStart = !hasEarlier
        var ownerTurn = false
        var beganReply = false
        var mayStartFromSynthetic = true
        var trigger: OCMessage?
        var keepsIncomingProse = false
        let outgoing = outgoingHandoffs(in: rows, shown: shown, gaps: gaps, quietTurns: quietTurns)
        for (position, row) in rows.enumerated() {
            if gaps.contains(row.id) {
                keepsIncomingProse = false
                knownStart = false
                ownerTurn = false
                beganReply = false
                mayStartFromSynthetic = true
                trigger = nil
            }
            // Never lift a later note past a card or receipt that is already
            // positioned in the transcript. An anchor on the live step itself
            // fixes its placement, not the audience of its unfinished text.
            if (keeping.contains(row.id) && row.id != liveStep) || (shown.contains(row.id) && row.type == "synthetic") {
                // A background media receipt can arrive between turns.
                // It separates the display, but can't claim the next prompt.
                if trigger != nil || OCMadeMediaNotice(row) == nil { beganReply = true }
                trigger = nil
            }
            switch row.type {
            case "idle":
                keepsIncomingProse = false
                knownStart = true
                ownerTurn = false
                beganReply = false
                mayStartFromSynthetic = true
                trigger = nil
            case "user":
                if !isInternalInput(row) {
                    ownerTurn = true
                    trigger = nil
                } else if knownStart && !ownerTurn && !beganReply && trigger?.type != "user" {
                    // A verified handoff takes precedence over preliminary context.
                    // A formatted/attached handoff keeps its normal presentation.
                    trigger = isPlainHandoff(row) || !shown.contains(row.id) ? row : nil
                }
            case "synthetic":
                // Protect the response to this wake without changing prose already folded before it.
                keepsIncomingProse = keepsIncomingProse || protectsReportReply(row)
                let metadata = OCMessage.metadata(row.raw)
                if OCMessage.sentByOwner(row.raw) || row.isOwnerAnswerReaction {
                    ownerTurn = true
                    trigger = nil
                } else if knownStart && !ownerTurn && !beganReply && trigger == nil && mayStartFromSynthetic {
                    if isBackground(metadata) { trigger = row }
                    else if !isContext(metadata["source"].string) { mayStartFromSynthetic = false }
                }
            case "assistant":
                beganReply = true
                let handoff = outgoing[row.id]
                // OCThread only supplies a settled live step after proving a
                // canonical ending in the witnessed, still-active native turn.
                let awaitingQuietIdle = !keepsIncomingProse && liveStep == row.id && row.finish == "stop" &&
                    !keeping.contains(row.id) && !preserving.contains(row.id)
                guard handoff != nil || trigger != nil || awaitingQuietIdle else { continue }
                let parts = row.parts
                // This preamble opens a review for the owner, not a note to
                // the worker who sent the preceding update.
                if parts.contains(where: \.isNativeMockupQuestion) {
                    trigger = nil
                    continue
                }
                let saved = quietTurns?.reply(in: row.id)
                let quietReply = saved.flatMap { $0.words.count == parts.count ? $0 : nil }
                let reply = quietReply == nil ? OCNormalizedReply(row) : nil
                func words(at offset: Int) -> String? {
                    if let quietReply { return quietReply.words[offset]?.text }
                    return reply?.words(in: parts[offset])
                }
                let answered = parts.firstIndex(where: \.isAnsweredQuestion)
                let cause = keepsIncomingProse ? nil : trigger.flatMap { keeping.contains($0.id) ? nil : $0.id }
                let beforeTool = cause == nil ? nil : answered ?? parts.lastIndex(where: called)
                let failed = row.raw["error"] != .null || row.retryAttempt != nil
                let keepsFailureWords = failed && !(beforeTool.map { index in
                    parts.indices.dropFirst(index + 1).contains { words(at: $0) != nil }
                } ?? false)
                let delivery = row.hasConversationToolFiles
                let waiting = awaitingQuietIdle || (cause != nil && liveStep == row.id && row.finish == nil &&
                    !failed && !delivery && !parts.contains { $0.tool?.name == "question" })

                for (offset, part) in parts.enumerated() {
                    guard !releasedParts.contains(part.id), let words = words(at: offset) else { continue }
                    let sent = handoff?[part.id]
                    // A routine ending must not fold the only explanation of a failed send.
                    if sent?.failed == true {
                        result.failedHandoffWords.insert(part.id)
                        continue
                    }
                    if let cause, let beforeTool, offset < beforeTool, !keepsFailureWords, sent?.background != false {
                        result.attached[cause, default: []].append(Note(id: part.id, sourceMessage: row.id,
                                                                       text: words, position: position, offset: offset))
                    } else if let anchor = sent?.anchor, !keepingOutgoing.contains(row.id) {
                        result.attached[row.id, default: []].append(Note(id: part.id, sourceMessage: row.id,
                                                                        text: words, position: position, offset: offset, handoff: anchor))
                        if watchingHandoff.contains(part.id) { result.foldedWatchedHandoff.insert(part.id) }
                    } else if waiting, offset >= (beforeTool ?? 0), sent?.failed != true {
                        // Keep words in the native row, but don't preview them either in
                        // the transcript or in an already-open disclosure.
                        result.heldReply = row.id
                        result.heldParts.insert(part.id)
                    } else {
                        // A separate closing reply can start streaming before it makes this prose fold.
                        if sent?.background == true, watchingHandoff.contains(part.id) {
                            result.pendingWatchedHandoff.insert(part.id)
                        }
                        continue
                    }
                    result.hidden[row.id, default: []].insert(part.id)
                }

                if answered != nil {
                    ownerTurn = true
                    trigger = nil
                }
                guard cause != nil else { continue }
                guard beforeTool != nil else {
                    if row.finish != nil, shown.contains(row.id) { trigger = nil }
                    continue
                }
                let hidden = result.hidden[row.id] ?? []
                if preserving.contains(row.id) || failed || delivery ||
                    parts.indices.contains(where: { !hidden.contains(parts[$0].id) && words(at: $0) != nil }) { trigger = nil }
            default:
                if shown.contains(row.id) { trigger = nil }
            }
        }
        return result
    }

    private struct HandoffPart {
        let anchor: String?
        let background: Bool
        let failed: Bool
    }

    /// Look back from the next visible closing reply, without crossing a new
    /// request or an idle receipt. Unfinished prose is never held for this.
    private static func outgoingHandoffs(in rows: [OCMessage], shown: Set<String>, gaps: Set<String>,
                                         quietTurns: OCQuietTurns?) -> [String: [String: HandoffPart]] {
        var result: [String: [String: HandoffPart]] = [:]
        var laterReply = false
        for row in rows.reversed() {
            defer { if gaps.contains(row.id) { laterReply = false } }
            switch row.type {
            case "idle":
                laterReply = false
            case "user" where !isInternalInput(row):
                laterReply = false
            case "assistant":
                let failure = row.raw["error"] != .null || row.retryAttempt != nil
                if failure { laterReply = false }
                guard shown.contains(row.id), row.finish != nil || failure ||
                        row.raw["content"].array.contains(where: { $0["type"] == "tool" }) else { continue }
                let parts = row.parts
                let afterTools = parts.lastIndex { $0.type == "tool" }.map { $0 + 1 } ?? 0
                if !failure, row.finish == "stop", !laterReply {
                    laterReply = quietTurns?.reply(in: row.id)?.words.dropFirst(afterTools).contains { $0 != nil }
                        ?? parts[afterTools...].contains { row.words(in: $0) != nil }
                }
                let canFold = laterReply && !failure && !parts.contains { $0.tool?.name == "question" }
                var nextHandoff: HandoffPart?
                for part in parts.reversed() {
                    if part.type == "tool" {
                        nextHandoff = handoffAttempt(part, from: row.raw["sessionID"].string).map { sent in
                            let status = part.tool?.status
                            let failed = !sent && (status == "error" || status == "completed")
                            return HandoffPart(anchor: canFold && sent ? part.id : nil,
                                               background: (sent || status == "running") && !failure, failed: failed)
                        }
                    } else if part.transcriptText != nil, let nextHandoff {
                        result[row.id, default: [:]][part.id] = nextHandoff
                    }
                }
            default: break
            }
        }
        return result
    }
    /// Nil is an ordinary tool. A failed or incomplete handoff keeps its
    /// explanation out of the incoming working-note fold.
    private static func handoffAttempt(_ part: OCMessagePart, from sessionID: String?) -> Bool? {
        guard let tool = part.tool else { return nil }
        let completed = tool.status == "completed" && tool.error == .null
        if completed, OCToolCard.taskReceipt(part.raw) != nil { return true }
        if tool.name == "subagent" { return false }
        guard tool.name == "execute" else { return nil }
        // Only a recorded cross-session call proves intent or delivery.
        let calls = part.raw["state"]["metadata"]["toolCalls"].array.filter { call in
            guard (call["tool"].string ?? call["name"].string) == "opencode.session.prompt",
                  let target = call["input"]["sessionID"].string, !target.isEmpty else { return false }
            return target != sessionID
        }
        if !calls.isEmpty {
            return completed && calls.contains { $0["status"] == "completed" }
        }
        return ["streaming", "running", "error"].contains(tool.status) ? false : nil
    }

    private static func called(_ part: OCMessagePart) -> Bool {
        // A partially generated or malformed tool input is not a call.
        guard let tool = part.tool else { return false }
        switch tool.status {
        case "running", "completed": return true
        case "error": return part.raw["time"]["ran"].int != nil
        default: return false
        }
    }

    private static func isBackground(_ metadata: OCValue) -> Bool {
        switch metadata["source"].string {
        case "subagent", "shell", "codemode", "automation", "unbound-check",
             "unbound-finish", "unbound-updates": true
        case "unbound-ledger": metadata["check"].bool == true
        default: false
        }
    }

    /// These Role notices add context to a turn; they don't start one.
    static func isContextNote(_ row: OCMessage) -> Bool {
        row.type == "synthetic" && !OCMessage.sentByOwner(row.raw)
            && (isContext(OCMessage.metadata(row.raw)["source"].string) || row.raw["description"] == "Hindsight memory")
    }

    private static func isContext(_ source: String?) -> Bool {
        switch source {
        case "unbound-movement", "unbound-wrap-up", "unbound-ledger", "unbound-notes",
             "unbound-reaction", "unbound-earlier", "unbound-result-return": true
        default: false
        }
    }

    /// Stock wraps background reports for the model. The disclosure shows the report itself.
    static func backgroundText(_ row: OCMessage) -> String? {
        guard let text = row.text else { return nil }
        if row.type == "synthetic", text.hasPrefix("<background-result"), let start = text.firstIndex(of: "\n"),
           let end = text.range(of: "\n</background-result>", options: .backwards), start < end.lowerBound {
            return String(text[text.index(after: start)..<end.lowerBound])
        }
        return text
    }

    static func isPlainHandoff(_ row: OCMessage) -> Bool {
        guard isHandoff(row), let text = row.text, text.contains(where: { !$0.isWhitespace }),
              row.raw["files"].array.isEmpty, row.raw["content"].array.isEmpty,
              OCTaskBrief.suggestion(text) == nil, OCTaskBrief.text(text, inTask: true) == nil else { return false }
        let sent = OCSentText.read(row.raw, text: text)
        return sent.reply == nil && sent.pastes.isEmpty && sent.comments == nil
    }
}

extension OCInternalMessages.Item {
    /// A pinned card can share its position with a quiet disclosure. Feed
    /// only the quiet notes to that disclosure; the message still owns its
    /// cards and any separately anchored handoff notes.
    var forDisclosure: Self {
        guard showsMessage, first.type == "assistant", notes.contains(where: { $0.handoff == nil }) else { return self }
        var item = self
        item.showsMessage = false
        item.notesByMessage = notesByMessage.mapValues { $0.filter { $0.handoff == nil } }
        return item
    }
}
