import SwiftUI

/// Reader-only selection and notes. Open/Done belongs to the server, not this view.
@MainActor @Observable final class OCVisitorReview {
    enum NoteTarget: Hashable {
        case comment(String)
        case selection(Set<String>)
    }

    struct SelectionRow: Equatable {
        let id: String
        let done: Bool
    }

    struct DictationKey: Hashable {
        let profile: String
        let artifact: String
        let sceneID: UUID?

        init(profile: String, artifact: String, sceneID: UUID? = nil) {
            (self.profile, self.artifact, self.sceneID) = (profile, artifact, sceneID)
        }
    }

    private(set) var detail: String? {
        didSet {
            guard detail != oldValue else { return }
            let previous = oldValue.map(NoteTarget.comment) ?? .selection(selected)
            dictations[previous]?.leave(cancellingCommit: true)
        }
    }
    private(set) var showsDone = false
    private(set) var selected: Set<String> = [] {
        didSet {
            guard selected != oldValue else { return }
            let previous = dictations[.selection(oldValue)]
            previous?.leave(cancellingCommit: true)
            let incoming = selectionDrafts[selected]
            if !oldValue.isEmpty { selectionDrafts[oldValue] = selectionNote.isEmpty ? nil : selectionNote }
            selectionNote = incoming ?? ""
        }
    }
    private(set) var seen: Set<String>
    var notes: [String: String] = [:]
    var selectionNote = ""
    /// Each selection has its own note, whether typed or dictated.
    private var selectionDrafts: [Set<String>: String] = [:]
    @ObservationIgnored private var dictated = Set<NoteTarget>()
    @ObservationIgnored private var dictations: [NoteTarget: OCArtifactDraftDictation] = [:]

    var noteTarget: NoteTarget { detail.map(NoteTarget.comment) ?? .selection(selected) }

    func dictation(for target: NoteTarget) -> OCArtifactDraftDictation {
        if let kept = dictations[target] { return kept }
        let draft = OCArtifactDraftDictation()
        dictations[target] = draft
        return draft
    }

    var retainedDrafts: Bool {
        !selected.isEmpty || notes.values.contains(where: { !$0.isEmpty }) ||
        !selectionNote.isEmpty || selectionDrafts.values.contains(where: { !$0.isEmpty }) ||
        dictations.values.contains(where: { $0.recording.needsDraft })
    }

    func clearSelection() { selected.removeAll() }

    func leaveNote() { dictations[noteTarget]?.leave(cancellingCommit: true) }

    func blocksGroupSend(_ id: String) -> Bool {
        guard let draft = dictations[.comment(id)] else { return false }
        return draft.recording.busy || draft.blocksAction
    }

    func note(_ target: NoteTarget) -> String {
        switch target {
        case let .comment(id): notes[id] ?? ""
        case let .selection(ids): ids == selected ? selectionNote : selectionDrafts[ids] ?? ""
        }
    }

    func editNote(_ text: String, in target: NoteTarget) {
        writeNote(text, in: target)
        dictations[target]?.recording.edited(text)
    }

    private func writeNote(_ text: String, in target: NoteTarget, dictated: Bool = false) {
        if dictated { self.dictated.insert(target) }
        switch target {
        case let .comment(id): notes[id] = text
        case let .selection(ids):
            if dictated || selectionDrafts[ids] != nil || ids != selected { selectionDrafts[ids] = text }
            if ids == selected { selectionNote = text }
        }
    }

    func dictationDestination(_ target: NoteTarget, dictation: OCArtifactDraftDictation) -> OCDictation.Destination {
        dictations[target] = dictation
        return dictation.destination(text: Binding { [weak self] in self?.note(target) ?? "" } set: { [weak self] text in
            self?.writeNote(text, in: target, dictated: true)
        })
    }

    func retainDictation(_ key: DictationKey) { OCUnsent.keep(self, for: key) }

    func releaseDictation(_ key: DictationKey) {
        if !retainedDrafts,
           !dictated.contains(where: { !note($0).isEmpty }),
           OCUnsent.value(key, as: OCVisitorReview.self) === self {
            OCUnsent.keep(nil as OCVisitorReview?, for: key)
        }
    }

    init(seen: Set<String> = []) { self.seen = seen }

    func open(_ key: String, done: Bool) {
        filter(done: done)
        inspect(key)
    }

    func inspect(_ key: String) {
        seen.insert(key)
        detail = key
    }

    func showList() { detail = nil }

    func filter(done: Bool) {
        guard showsDone != done else { return }
        showsDone = done
        selected.removeAll()
        selectionNote = ""
        detail = nil
    }

    func includeDetail() {
        if let detail { selected.insert(detail) }
        showList()
    }

    func toggle(_ key: String) {
        if selected.remove(key) == nil {
            selected.insert(key)
            seen.insert(key)
        }
    }

    func toggleAll(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        if selected.isSuperset(of: keys) {
            selected.subtract(keys)
        } else {
            selected.formUnion(keys)
            seen.formUnion(keys)
        }
    }

    func retainSelection(_ keys: Set<String>) {
        let kept = selected.intersection(keys)
        guard kept != selected else { return }
        if !kept.isEmpty, !selectionNote.isEmpty { selectionDrafts[kept] = selectionNote }
        selected = kept
    }

    /// Prunes selected comments whose loaded row left the active filter, and
    /// removes absent IDs once the complete list proves they were deleted.
    /// While more pages may load, an absent ID stays selected because its page
    /// may simply not have arrived yet.
    func pruneSelection(_ rows: [SelectionRow], loading: Bool, hasMore: Bool,
                        failed: Bool, available: Bool, ready: Bool) {
        guard ready else { return }
        var loaded: [String: Bool] = [:]
        for row in rows { loaded[row.id] = row.done }
        let complete = available && !loading && !hasMore && !failed
        var kept = Set<String>()
        for id in selected {
            if let done = loaded[id] {
                if done == showsDone { kept.insert(id) }
            } else if !complete {
                kept.insert(id)
            }
        }
        retainSelection(kept)
    }

    func sent(_ keys: [String], isSelection: Bool) {
        if isSelection {
            let target = NoteTarget.selection(selected)
            dictated.remove(target)
            selectionDrafts[selected] = nil
            selectionNote = ""
            dictations.removeValue(forKey: target)?.cancel()
        }
        let priorSelectionNote = selectionNote
        selected.subtract(keys)
        if !isSelection && !selected.isEmpty && selectionNote.isEmpty {
            selectionNote = priorSelectionNote
        }
        for key in keys {
            let target = NoteTarget.comment(key)
            dictated.remove(target)
            dictations.removeValue(forKey: target)?.cancel()
            notes[key] = nil
        }
        if isSelection || selected.isEmpty { selectionNote = "" }
    }
}


/// The visitor inbox and review state for one open reader.
@MainActor @Observable final class OCVisitorReviewSession {
    var review: OCVisitorReview
    var showing = false
    var noteFocused = false
    var inspectorOpen = false
    var dismissInspector = 0
    var revealPin = 0
    var loadedVisit: String?
    var inbox = OCVisitorInbox()
    var namedInbox = OCVisitorInbox()
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var dictationKey: OCVisitorReview.DictationKey?
    @ObservationIgnored private var leaveTask: Task<Void, Never>?

    init(review: OCVisitorReview = OCVisitorReview()) { self.review = review }

    func attach(_ id: UUID, key: OCVisitorReview.DictationKey? = nil) {
        owner = id
        if let key { dictationKey = key }
        leaveTask?.cancel()
        leaveTask = nil
    }

    func detach(_ id: UUID, key: OCVisitorReview.DictationKey) {
        guard owner == id else { return }
        owner = nil
        dictationKey = key
        let departingReview = review
        if departingReview.retainedDrafts { departingReview.retainDictation(key) }
        leaveTask = Task { @MainActor [weak self] in
            // A hosting view can disappear briefly without closing the artifact.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, self?.owner == nil else { return }
            departingReview.leaveNote()
            departingReview.releaseDictation(key)
        }
    }

    func finish() {
        leaveTask?.cancel()
        leaveTask = nil
        owner = nil
        guard let key = dictationKey else { return }
        dictationKey = nil
        if review.retainedDrafts { review.retainDictation(key) }
        review.leaveNote()
        review.releaseDictation(key)
    }
}
