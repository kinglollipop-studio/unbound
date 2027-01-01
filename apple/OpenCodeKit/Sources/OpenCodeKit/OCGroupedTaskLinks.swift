import Foundation

/// Optional presentation metadata on existing coordinator notes. The note says
/// which tasks the reply may name; only OpenCode's direct children can open.
enum OCGroupedTaskLinks {
    private static let sources = ["unbound-wrap-up", "unbound-updates", "unbound-movement"]
    private static let key = "unbound.taskLinks"

    private enum NoteScope: Equatable { case grouped, working }

    private static func noteScope(_ row: OCMessage) -> NoteScope? {
        let metadata = row.raw["metadata"]
        guard row.type == "synthetic", let source = metadata["source"].string, sources.contains(source),
              metadata[key] != .null else { return nil }
        guard source == "unbound-movement" else { return .grouped }
        // Role's movement note reports running workers only, not results or decisions.
        guard let text = row.text, text.hasPrefix("<still-running>\n"), text.hasSuffix("\n</still-running>") else { return nil }
        return .working
    }

    enum Section: String, Hashable {
        case needs, done, working

        init?(heading: String) {
            switch heading.last == ":" ? String(heading.dropLast()) : heading {
            case "Needs you": self = .needs
            case "Done": self = .done
            case "Still working": self = .working
            default: return nil
            }
        }
    }

    struct Anchor: Equatable {
        let section: Section
        let block: Int
        let line: Int
        let text: String
    }

    private struct Item {
        let section: Section
        let childID: String
        let title: String

        init?(_ value: OCValue) {
            guard let section = value["section"].string.flatMap(Section.init(rawValue:)),
                  let id = value["childID"].string, !id.isEmpty,
                  let title = value["titleAtReport"].string, !title.isEmpty, title.utf8.count <= 2_400,
                  title == title.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.contains(where: \.isNewline) else { return nil }
            self.section = section
            childID = id
            self.title = title
        }
    }

    private struct Part {
        var headings: [Section] = []
        var lines: [Anchor] = []
        var words: [Int: AttributedString] = [:]

        init(_ blocks: [OCTranscriptBlock], settingsLinks: Bool) {
            var section: Section?
            for (index, block) in blocks.enumerated() {
                if case .heading(_, let heading) = block {
                    let rich = OCTranscriptBlock.styled(heading, files: true, settingsLinks: settingsLinks)
                    let displayed = String(rich.characters)
                    section = Self.range(displayed, at: 0, in: rich) == nil ? nil : Section(heading: displayed)
                    if let section { headings.append(section) }
                    continue
                }
                guard let text = block.linkable, OCTranscriptBlock.plainProse(text) else {
                    section = nil
                    continue
                }
                let item: Bool
                if case .item(_, let depth, _) = block {
                    guard depth == 0 else { continue }
                    item = true
                } else {
                    item = false
                }
                let rich = OCTranscriptBlock.styled(text, files: true, settingsLinks: settingsLinks)
                let displayed = String(rich.characters)
                var offset = 0
                for (line, slice) in displayed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                    defer { offset += slice.count + 1 }
                    if item && line > 0 { break }
                    let value = String(slice)
                    if !item, let heading = Section(heading: value), Self.range(value, at: offset, in: rich) != nil {
                        section = heading
                        headings.append(heading)
                    } else if let section, value.contains(":") {
                        lines.append(.init(section: section, block: index, line: line, text: value))
                    }
                }
                words[index] = rich
            }
        }

        func range(of title: String, at anchor: Anchor, in rich: AttributedString) -> Range<AttributedString.Index>? {
            guard anchor.text.hasPrefix(title + ":") else { return nil }
            let lines = String(rich.characters).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard lines.indices.contains(anchor.line), lines[anchor.line] == anchor.text else { return nil }
            let offset = lines.prefix(anchor.line).reduce(0) { $0 + $1.count + 1 }
            guard Self.range(title + ":", at: offset, in: rich) != nil else { return nil }
            return Self.range(title, at: offset, in: rich)
        }

        private static func range(_ words: String, at offset: Int, in rich: AttributedString) -> Range<AttributedString.Index>? {
            let start = rich.characters.index(rich.startIndex, offsetBy: offset)
            let end = rich.characters.index(start, offsetBy: words.count)
            let range = start..<end
            return rich[range].runs.allSatisfy { run in
                run.link == nil && run.inlinePresentationIntent?.contains(.code) != true
                    && run.inlinePresentationIntent?.contains(.strikethrough) != true
            } ? range : nil
        }
    }

    static func place(in messages: [OCMessage], children: [OCSession], available: [String: OCSession],
                      parentID: String, gaps: Set<String> = []) -> [String: [OCTranscriptReplyLink]] {
        guard !available.isEmpty, messages.contains(where: { noteScope($0) != nil }) else { return [:] }
        let direct = children.filter { $0.parentID == parentID && $0.id != parentID }
        let ids = Set(direct.map(\.id))
        var titles: [String: Set<String>] = [:]
        func remember(_ title: String?, for id: String) {
            guard let title, !title.isEmpty, ids.contains(id) else { return }
            titles[title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: []].insert(id)
        }
        for child in direct { remember(child.title, for: child.id) }
        for row in messages {
            if let child = reportedChild(row) { remember(row.raw["description"].string, for: child) }
            if row.type == "assistant" {
                for part in row.parts where part.type == "tool" {
                    guard let receipt = OCToolCard.taskReceipt(part.raw), receipt.isLaunch else { continue }
                    remember(part.raw["state"]["input"]["description"].string, for: receipt.id)
                }
            }
        }

        var placed: [String: [OCTranscriptReplyLink]] = [:]
        var pending: [(OCMessage, NoteScope)] = []
        for row in messages {
            if gaps.contains(row.id) { pending.removeAll() }
            if let scope = noteScope(row) {
                // Two candidate notes must not compete to name the same reply.
                if pending.count < 2 { pending.append((row, scope)) }
                continue
            }
            // Step notes can precede the input this step delivers, including a native child report.
            // The role plugin can also append its unannotated reminder about what is already open.
            if row.isReaction || reportedChild(row).map({ ids.contains($0) }) == true
                || isWaitingNote(row) { continue }
            guard row.type == "assistant" else { pending.removeAll(); continue }
            let parts = row.parts.compactMap { part in row.words(in: part).map { (part.id, $0) } }
            if parts.isEmpty && !row.hasConversationContent,
               !row.parts.contains(where: { $0.tool?.name == "question" || $0.tool?.name == "subagent" }) { continue }
            defer { pending.removeAll() }
            guard pending.count == 1, let (note, scope) = pending.first, row.finish != nil, row.raw["error"] == .null else { continue }
            let metadata = note.raw["metadata"][key]
            guard metadata["version"].int == 1, case .array(let rawItems) = metadata["items"],
                  !rawItems.isEmpty, rawItems.count <= 200 else { continue }
            let items = rawItems.compactMap(Item.init)
            guard items.count == rawItems.count, scope != .working || items.allSatisfy({ $0.section == .working }),
                  let at = note.createdAt, let written = row.createdAt, written >= at else { continue }

            let candidates = items.filter { item in
                guard let created = available[item.childID]?.createdAt else { return false }
                return created <= at
            }
            for item in candidates { remember(item.title, for: item.childID) }
            let grouped = parts.compactMap { id, text -> (String, Part)? in
                guard text.utf8.count <= 2_400, text.filter({ $0.isNewline }).count <= 22 else { return nil }
                let part = Part(OCTranscriptBlock.parse(text), settingsLinks: true)
                return part.headings.isEmpty ? nil : (id, part)
            }
            for (id, _) in grouped { placed[id] = [] }
            let counts = Dictionary(grouping: items, by: \.childID)
            let names = Dictionary(grouping: items) { $0.title.lowercased() }
            let sections = Dictionary(grouping: grouped.flatMap { $0.1.headings }, by: { $0 })
            for item in candidates {
                let name = item.title.lowercased()
                guard let child = available[item.childID], titles[name] == Set([item.childID]),
                      counts[item.childID]?.count == 1, names[name]?.count == 1, sections[item.section]?.count == 1 else { continue }
                let matches = grouped.flatMap { id, part in
                    part.lines.filter { $0.section == item.section && $0.text.hasPrefix(item.title + ":") }.map { (id, part, $0) }
                }
                guard matches.count == 1, let (id, part, anchor) = matches.first, let rich = part.words[anchor.block],
                      part.range(of: item.title, at: anchor, in: rich) != nil else { continue }
                // A colon in a title can make a shorter native title look like the same label.
                let prefixes = anchor.text.indices.filter { anchor.text[$0] == ":" }.map { anchor.text[..<$0].lowercased() }
                guard prefixes.filter({ titles[$0] != nil }) == [name] else { continue }
                placed[id, default: []].append(.init(reportID: note.id + ":" + child.id, child: child, title: item.title, grouped: anchor))
            }
        }
        return placed
    }

    private static func reportedChild(_ row: OCMessage) -> String? {
        guard row.type == "synthetic", row.raw["metadata"]["source"].string == "subagent" else { return nil }
        return row.raw["metadata"]["childID"].string
    }

    private static func isWaitingNote(_ row: OCMessage) -> Bool {
        row.type == "synthetic" && row.raw["metadata"]["source"].string == "unbound-updates"
            && row.text?.hasPrefix("<task-updates>\nStill waiting for the owner:\n") == true
    }

    static func styled(_ blocks: [OCTranscriptBlock], links: [OCTranscriptReplyLink],
                       settingsLinks: Bool = false) -> [Int: AttributedString] {
        let part = Part(blocks, settingsLinks: settingsLinks)
        var result: [Int: AttributedString] = [:]
        for link in links {
            guard let anchor = link.grouped, let url = link.url,
                  part.lines.filter({ $0.section == anchor.section && $0.text.hasPrefix(link.title + ":") }) == [anchor],
                  part.headings.filter({ $0 == anchor.section }).count == 1,
                  var rich = result[anchor.block] ?? part.words[anchor.block],
                  let range = part.range(of: link.title, at: anchor, in: rich) else { continue }
            rich[range].link = url
            result[anchor.block] = rich
        }
        return result
    }
}
