import SwiftUI

/// Looks at the board's already sorted result. It never ranks or moves a task itself.
enum OCTaskBoardMoves {
    static func samePlacement(_ before: [OCTaskSection], _ after: [OCTaskSection]) -> Bool {
        before.count == after.count && zip(before, after).allSatisfy { previous, current in
            previous.id == current.id && previous.rows.count == current.rows.count &&
                zip(previous.rows, current.rows).allSatisfy { $0.id == $1.id }
        }
    }

    static func between(_ before: [OCTaskSection], _ after: [OCTaskSection]) -> Set<String> {
        guard !samePlacement(before, after) else { return [] }

        let oldGroups = membership(before)
        let newGroups = membership(after)
        let shared = Set(oldGroups.keys).intersection(newGroups.keys)
        let crossed = shared.filter { oldGroups[$0] != newGroups[$0] }
        let stable = shared.subtracting(crossed)
        let oldSections = Set(before.map(\.id))
        let newSections = Set(after.map(\.id))
        let sharedSections = oldSections.intersection(newSections)
        let oldGroupIndex = Dictionary(uniqueKeysWithValues: before.lazy.map(\.id).filter(sharedSections.contains)
            .enumerated().map { ($1, $0) })
        let oldIndex = positions(before, keeping: stable)
        let newIndex = positions(after, keeping: stable)
        let oldRows = Dictionary(uniqueKeysWithValues: before.flatMap(\.rows).map { ($0.id, $0) })

        var result = crossed
        for (index, section) in after.filter({ sharedSections.contains($0.id) }).enumerated() {
            let groupMoved = oldGroupIndex[section.id] != index
            for task in section.rows where stable.contains(task.id) {
                guard groupMoved || oldIndex[task.id] != newIndex[task.id],
                      let old = oldRows[task.id] else { continue }
                let timeChanged = section.id == "resolved" ? old.resolvedAt != task.resolvedAt : old.changedAt != task.changedAt
                // Neighbours making room are not the subject of the cue.
                if timeChanged || old.status != task.status { result.insert(task.id) }
            }
        }
        return result
    }

    static func scrollTarget(for session: String, latest: [OCTaskSection],
                             rendered: [OCTaskSection]) -> OCTaskSection.Entry.ID? {
        guard let destination = latest.first(where: { $0.rows.contains { $0.id == session } }),
              rendered.contains(where: { $0.id == destination.id && $0.rows.contains { $0.id == session } }) else { return nil }
        return .init(section: destination.id, session: session)
    }

    private static func membership(_ sections: [OCTaskSection]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: sections.flatMap { section in section.rows.map { ($0.id, section.id) } })
    }

    private static func positions(_ sections: [OCTaskSection], keeping ids: Set<String>) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: sections.flatMap { section in
            section.rows.lazy.map(\.id).filter(ids.contains).enumerated().map { ($1, $0) }
        })
    }
}

/// A brief, non-sliding window collects adjoining inventory writes. Only the visual
/// list waits; counts, task details, navigation, and the workspace stay live.
@MainActor @Observable final class OCTaskBoardMotion {
    private static let rowLimit = 60

    /// These are the first four groups in Status order. Other groupings and
    /// the rest of the board keep the ordinary section renderer and updates.
    static func activeSections(in sections: [OCTaskSection], includeDone: Bool = false) -> [OCTaskSection]? {
        let active = Array(sections.prefix { ["input", "review", "working", "waiting"].contains($0.id) })
        if includeDone, active.count + 1 == sections.count, sections.last?.id == "resolved", withinLimit(sections) {
            // Keep the same identity when the last active row moves into an open Done group.
            return sections
        }
        return !active.isEmpty && withinLimit(active) ? active : nil
    }

    struct Scope: Equatable {
        let profile: String
        let thread: String
        let channel: String?
        let filters: OCTaskBoardFilters
        let collapsed: Set<String>
        let day: Date
        let available: Bool
        let reduceMotion: Bool
    }

    struct Update: Equatable {
        let scope: Scope
        let sections: [OCTaskSection]
    }

    private var placementCommit: UInt64 = 0
    private(set) var cueScope: Scope?
    private(set) var tinted: Set<String> = []
    private(set) var raised: Set<String> = []
    @ObservationIgnored private var shownEvidence: Update?
    @ObservationIgnored private var latest: Update?
    @ObservationIgnored private(set) var settlement: Task<Void, Never>?
    @ObservationIgnored private var arrival: Task<Void, Never>?
    @ObservationIgnored private var scrolling = false

    func sections(for update: Update) -> [OCTaskSection] {
        guard let held = shownEvidence, update.scope.available, held.scope == update.scope,
              !Self.moves(from: held, to: update).isEmpty else { return update.sections }
        let now = Date.now
        // Never hold a past continuation on screen to wait for a move cue.
        guard !held.sections.lazy.flatMap(\.rows).contains(where: { row in
            guard row.status == .waiting, case .schedule(let date)? = row.wait else { return false }
            return date <= now
        }) else { return update.sections }
        // The live list needs no observation until its normal placement is held.
        _ = placementCommit
        return held.sections
    }

    func update(_ update: Update, visible: @escaping (String) -> Bool) {
        latest = update
        guard let shown = shownEvidence, update.scope.available, shown.scope == update.scope,
              Self.withinLimit(update.sections), Self.withinLimit(shown.sections) else {
            reset()
            shownEvidence = update
            return
        }
        let moves = Self.moves(from: shown, to: update)
        if moves.isEmpty {
            // Render these fields immediately, including during a burst that
            // revisits the visible order. Keep them when the next move waits.
            shownEvidence = update
            return
        }
        // Keep using the first deadline, not "55 ms from the last event".
        guard settlement == nil else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(55))
        settlement = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.settle(visible: visible)
        }
    }

    func reset() {
        settlement?.cancel()
        arrival?.cancel()
        settlement = nil
        arrival = nil
        latest = nil
        shownEvidence = nil
        if cueScope != nil {
            cueScope = nil
            tinted = []
            raised = []
        }
    }

    func scrollPhaseChanged(isScrolling: Bool) {
        scrolling = isScrolling
        if isScrolling, !raised.isEmpty { raised = [] }
    }

    private func settle(visible: (String) -> Bool) {
        settlement = nil
        guard let shown = shownEvidence, let latest else { return }
        let moves = Self.moves(from: shown, to: latest)
        guard !moves.isEmpty else {
            shownEvidence = latest
            return
        }
        let candidates = moves.intersection(Self.expandedSections(latest).lazy.flatMap(\.rows).map(\.id))
        guard !candidates.isEmpty else {
            shownEvidence = latest
            placementCommit &+= 1
            return
        }
        // One native layout transaction moves the whole batch. If any move has
        // an unverified endpoint, commit without motion and keep the arrival tint.
        let glides = glideable(moves, from: shown, to: latest, visible: visible) == moves
        arrival?.cancel()
        withAnimation(glides ? .smooth(duration: 0.28) : nil) {
            // The first invalidation must carry the layout transaction, not
            // publish the new placement through a separate, unanimated cue.
            shownEvidence = latest
            cueScope = latest.scope
            tinted = candidates
            raised = glides ? moves : []
            placementCommit &+= 1
        }
        arrival = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(290)) } catch { return }
            self?.raised = []
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            withAnimation(.easeOut(duration: 0.24)) {
                self?.tinted = []
                self?.cueScope = nil
            }
        }
    }

    private static func withinLimit(_ sections: [OCTaskSection]) -> Bool {
        sections.reduce(0) { $0 + $1.rows.count } <= rowLimit
    }

    private static func moves(from shown: Update, to update: Update) -> Set<String> {
        guard withinLimit(shown.sections), withinLimit(update.sections) else { return [] }
        let moves = OCTaskBoardMoves.between(shown.sections, update.sections)
        guard !moves.isEmpty else { return [] }
        // A task entering or leaving the active block must update immediately:
        // holding its old placement could show it both here and in Done.
        let before = Set(shown.sections.lazy.flatMap(\.rows).map(\.id))
        let after = Set(update.sections.lazy.flatMap(\.rows).map(\.id))
        return before == after ? moves : []
    }

    private func glideable(_ moves: Set<String>, from before: Update, to after: Update,
                           visible: (String) -> Bool) -> Set<String> {
        guard !scrolling, !after.scope.reduceMotion, !moves.isEmpty else { return [] }
        let source = Self.expandedSections(before)
        let target = Self.expandedSections(after)
        let oldIDs = Set(source.map(\.id))
        // A source frame is not a usable destination estimate if the layout
        // leading to it has changed. This also catches a newly inserted group
        // above a row whose own section did not move.
        let stablePrefix = zip(source, target).prefix { old, new in
            old.id == new.id && old.rows.elementsEqual(new.rows, by: { $0.id == $1.id })
        }.count
        func sameUnmovedRows(_ old: OCTaskSection, _ new: OCTaskSection) -> Bool {
            let previous = old.rows.lazy.map(\.id).filter { !moves.contains($0) }
            let current = new.rows.lazy.map(\.id).filter { !moves.contains($0) }
            return previous.elementsEqual(current)
        }

        var glides: Set<String> = []
        for (sectionIndex, section) in target.enumerated() {
            guard sectionIndex <= stablePrefix, source.indices.contains(sectionIndex) else { break }
            let old = source[sectionIndex]
            if old.id == section.id {
                // New or removed rows in this section can also shift its old
                // anchors, independently of the task that's actually moving.
                guard sameUnmovedRows(old, section) else { continue }
                for (index, row) in section.rows.enumerated() where moves.contains(row.id) && visible(row.id) {
                    guard old.rows.indices.contains(index) else { continue }
                    let anchor = old.rows[index].id
                    if section.rows.contains(where: { $0.id == anchor }), visible(anchor) { glides.insert(row.id) }
                }
            } else if !oldIDs.contains(section.id), section.id != "resolved",
                      target.dropFirst(sectionIndex + 1).first?.id == old.id,
                      section.rows.allSatisfy({ moves.contains($0.id) }),
                      let anchor = old.rows.first?.id, visible(anchor) {
                // A newly appearing heading can only use the old row just
                // below where it will be inserted, not another moving group.
                for row in section.rows where visible(row.id) { glides.insert(row.id) }
            }
        }
        return glides
    }

    private static func expandedSections(_ update: Update) -> [OCTaskSection] {
        let searching = !update.scope.filters.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return update.sections.filter { searching || !update.scope.collapsed.contains($0.id) }
    }
}
