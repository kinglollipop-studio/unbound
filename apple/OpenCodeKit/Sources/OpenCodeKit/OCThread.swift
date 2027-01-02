import Foundation
import Observation

/// One text in a reply. OpenCode numbers a reply's texts separately from its other parts.
struct OCWrittenText: Hashable {
    let messageID: String
    let ordinal: Int
}

extension OCMessage {
    /// This reply with more of a text than it had. Nil when the reply doesn't have that text, or has other words in it.
    func showing(_ words: String, at ordinal: Int) -> OCMessage? {
        var content = raw["content"].array
        let texts = content.indices.filter { content[$0]["type"] == "text" }
        guard type == "assistant", texts.indices.contains(ordinal) else { return nil }
        let shown = content[texts[ordinal]]["text"].string ?? ""
        if shown.utf8.starts(with: words.utf8) { return self }
        guard words.utf8.starts(with: shown.utf8) else { return nil }
        content[texts[ordinal]]["text"] = .string(words)
        return replacingTextContent(content)
    }
}

@Observable @MainActor
final class OCThread: Identifiable {
    nonisolated let id: String
    let client: OCSessionClient
    let modelChanges = OCSessionModelChanges()
    let projectRouting = OCProjectRouting()
    private(set) var messageDeletions: OCMessageDeletions
    @ObservationIgnored var onDeletionProjectionChanged: (() -> Void)?
    @ObservationIgnored var onAssistantModel: ((OCTaskObservedModel) -> Void)?
    private let profile: String
    var session: OCSession {
        didSet {
            if oldValue.archivedAt == nil, session.archivedAt != nil { clearDecisionLists() }
            if oldValue.directory != session.directory || oldValue.workspaceID != session.workspaceID {
                clearDecisionLists()
                voiceCaptions = Self.voiceWriter(client: client, session: session)
                messageDeletions.onProjectionChanged = nil
                messageDeletions = .scoped(api: client.api, session: session)
                watchDeletionProjection()
                noteCorrections()
            }
        }
    }
    private(set) var voiceCaptions: OCLiveTranscriptWriter?
    @ObservationIgnored private var currentTranscriptRows: [OCMessage] = []
    @ObservationIgnored private var filteredTimeline: (revision: Int, mask: UUID, rows: [OCMessage])?
    @ObservationIgnored private var quietTurnIndex = OCQuietTurnIndex()
    @ObservationIgnored private var quietCache: (revision: Int, hasEarlier: Bool, gaps: Set<String>, turns: OCQuietTurns)?
    @ObservationIgnored private var quietRevision = 0
    @ObservationIgnored private var closedTurnEnd = 0
    private var loadingConversationCopy = false
    @ObservationIgnored private var chosePositionDuringCopyRead = false
    @ObservationIgnored private var reportBeforeTail: Bool?
    private(set) var transcriptRevision = 0
    /// Advances on every successful whole-snapshot read, even when nothing in it changed.
    var snapshotRevision = 0
    /// Advances when the workspace applies fresh server session metadata, even when unchanged.
    var freshSessionRevision = 0
    private var liveTranscriptTail: OCMessage?

    /// Structural readers get the latest native rows when they next project, without
    /// asking for a new projection for every word in an already readable last part.
    var transcriptRows: [OCMessage] {
        _ = transcriptRevision
        return currentTranscriptRows
    }

    /// Read this on the same structural observation as the transcript. Live
    /// words in an open tail don't change who a closed turn belongs to.
    var quietTurns: OCQuietTurns {
        let rows = transcriptRows
        let hasEarlier = transcriptStartMayBeMissing
        let gaps = Set(historyGaps.map(\.before))
        if let cached = quietCache, cached.revision == quietRevision,
           cached.hasEarlier == hasEarlier, cached.gaps == gaps { return cached.turns }
        let turns = quietTurnIndex.refresh(in: rows, hasEarlier: hasEarlier, gaps: gaps)
        quietCache = (quietRevision, hasEarlier, gaps, turns)
        return turns
    }

    var quietTurnClassifications: Int { quietTurnIndex.classifications }
    var quietTurnScans: Int { quietTurnIndex.scans }

    /// All timeline consumers see the same complete rows before deriving any cards,
    /// parts or attachments. History reconciliation still uses the native records.
    var timelineRows: [OCMessage] {
        guard historyVisibilityReady else { return [] }
        let deletions = messageDeletions
        let removed = deletions.removedIDs
        let rows = transcriptRows
        guard !removed.isEmpty else {
            filteredTimeline = nil
            return rows
        }
        let revision = transcriptRevision, mask = deletions.maskVersion
        if let cached = filteredTimeline, cached.revision == revision, cached.mask == mask { return cached.rows }
        // The visible leaf gets live tail words separately. Do not copy or
        // scan history again for each delta in a structurally unchanged reply.
        let filtered = rows.filter { !removed.contains($0.id) }
        filteredTimeline = (revision, mask, filtered)
        return filtered
    }

    func refreshMessageDeletions() async {
        guard !deactivated, !Task.isCancelled else { return }
        await messageDeletions.refresh(api: client.api, session: session)
    }

    var deletionIsIdle: Bool {
        connected && loaded && !snapshotTimedOut && !working && !waitingForUser && !hasPendingDelivery
            && inbox.isEmpty && accepted.isEmpty && writingMessages.isEmpty && session.archivedAt == nil
    }

    var deletableMessageIDs: Set<String> {
        guard deletionIsIdle, messageDeletions.revision != nil, !messageDeletions.writing else { return [] }
        let removed = messageDeletions.removedIDs
        var eligible = Set<String>()
        var settledTurn = true
        for row in transcriptRows.reversed() {
            let validID = row.id.hasPrefix("msg_") && !removed.contains(row.id)
            switch row.type {
            case "assistant":
                let settled = row.raw["time"]["completed"] != .null && row.raw["content"].array.allSatisfy {
                    $0["type"] != "tool" || ["completed", "error"].contains($0["state"]["status"].string)
                }
                if !settled { settledTurn = false }
                if settled, validID { eligible.insert(row.id) }
            case "user":
                if settledTurn, validID { eligible.insert(row.id) }
                settledTurn = true
            case "idle":
                settledTurn = true
            default:
                break
            }
        }
        return eligible
    }

    func deleteMessage(_ id: String) async {
        guard deletableMessageIDs.contains(id) else { return }
        await messageDeletions.delete(root: id, api: client.api, session: session)
    }

    func restoreMessage(_ choice: OCMessageDeletions.Restoration) async {
        guard connected else { return }
        await messageDeletions.restore(choice, api: client.api, session: session)
    }

    var rows: [OCMessage] {
        get {
            _ = liveTranscriptTail
            return transcriptRows
        }
        set { setTranscriptRows(newValue) }
    }

    private func reconcileTranscriptRows(_ rows: [OCMessage]) {
        guard rows.count == currentTranscriptRows.count else {
            setTranscriptRows(rows)
            return
        }
        // Use the same comparison to decide whether to publish and whether
        // the changed rows can affect a closed turn.
        let firstChange: Int? = currentTranscriptRows.withUnsafeBufferPointer { before in
            rows.withUnsafeBufferPointer { after in
                before.baseAddress == after.baseAddress ? nil : before.indices.first { before[$0] != after[$0] }
            }
        }
        guard let firstChange else { return }
        setTranscriptRows(rows, firstChange: firstChange)
    }

    private func setTranscriptRows(_ rows: [OCMessage], firstChange: Int? = nil) {
        let end = rows.lastIndex { $0.type == "idle" }.map { $0 + 1 } ?? rows.startIndex
        if end != closedTurnEnd || (firstChange.map { $0 < end } ??
                                    !currentTranscriptRows[..<closedTurnEnd].elementsEqual(rows[..<end])) {
            quietRevision &+= 1
        }
        closedTurnEnd = end
        currentTranscriptRows = rows
        if let observed = OCTaskObservedModel.latestAssistant(in: rows) { onAssistantModel?(observed) }
        reportBeforeTail = nil
        transcriptRevision &+= 1
        if liveTranscriptTail != nil { liveTranscriptTail = nil }
        noteNativeMessages()
        let next = OCTranscriptArtifact.reconcile(rows, on: client.api.baseURL, keeping: artifactPlacement)
        if next != artifactPlacement { artifactPlacement = next }
    }

    /// The visible row gets the current words, but never restores content that the transcript folded away.
    func displayingLiveWords(in projected: OCMessage) -> OCMessage {
        guard let tail = liveTranscriptTail, tail.id == projected.id else { return projected }
        var content = projected.raw["content"].array
        let current = tail.raw["content"].array
        // The projection keeps native offsets, inserting null where a part is held or folded.
        // Never overlay a masked slot or change any of the projected part's other metadata.
        guard content.count == current.count, content.last?["type"] == "text",
              let words = current.last?["text"].string else { return projected }
        content[content.count - 1]["text"] = .string(words)
        return projected.replacingTextContent(content)
    }

    private var artifactPlacement = OCTranscriptArtifact.Placement()
    var transcriptArtifacts: [String: [OCTranscriptArtifact]] {
        guard historyVisibilityReady else { return [:] }
        guard !messageDeletions.removedIDs.isEmpty else { return artifactPlacement.cards }
        // A later tool receipt can change an earlier card, even when it has no card of its own.
        return OCTranscriptArtifact.reconcile(timelineRows, on: client.api.baseURL, keeping: artifactPlacement).cards
    }
    var hasReadableHistory: Bool { !transcriptArtifacts.isEmpty || timelineRows.contains(where: \.isReadableHistoryAnchor) }
    var childSessions: [OCSession] = [] {
        didSet {
            guard !updatingChildCounters else { return }
            childIDs = Set(childSessions.map(\.id))
            let shown = Dictionary(transcriptChildren.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard shown.count != childSessions.count
                || !childSessions.allSatisfy({ shown[$0.id]?.isSame(exceptCounters: $0) == true }) else { return }
            transcriptChildren = childSessions
        }
    }
    @ObservationIgnored private var updatingChildCounters = false
    @ObservationIgnored private(set) var childIDs: Set<String> = []
    @ObservationIgnored var cachedChild: ((String) -> OCSession?)?
    @ObservationIgnored var confirmChildView: ((OCSession) -> OCSession)?
    @ObservationIgnored private var childRead: Task<Void, Never>?
    @ObservationIgnored private var childRetryDelay: Task<Void, Error>?
    @ObservationIgnored private var childSnapshotRead: Task<Void, Never>?
    @ObservationIgnored private var changesDuringChildSnapshot = Set<String>()
    @ObservationIgnored private var needsChildrenSnapshot = true
    @ObservationIgnored private var publishedLiveChildren = false
    @ObservationIgnored private var changedChildren: [String: UUID] = [:]
    var reconcilingChildren: Bool { childSnapshotRead != nil }
    @ObservationIgnored private var serviceQuestionRead: UInt64 = 0
    /// The tasks as the conversation shows them. A working task counts up with every step, and drawing the whole
    /// conversation again for that would change nothing in it.
    private(set) var transcriptChildren: [OCSession] = []
    /// A visible message present when this transcript was following its true end.
    @ObservationIgnored var transcriptEndMessage: String?
    /// The line to come back to. Nil for someone who is at the end.
    @ObservationIgnored var readingPlace: OCReadingPlace?
    /// Brings `readingPlace` up to date before another conversation takes the screen.
    @ObservationIgnored var leavesTranscript: (() -> Void)?
    /// A resumed chat can have native history before its other reads finish.
    var hasLiveTranscript: Bool { loaded || hasLiveMessages }
    var active: Set<String> = []
    var inbox: [OCValue] = [] { didSet { noteNativeMessages() } }
    private var accepted: [OCQueuedPrompt] = [] { didSet { noteNativeMessages() } }
    /// The newer message for each one the owner edited. OpenCode keeps it with the newer message, so every device has it.
    private(set) var corrections: [String: String] = [:]
    /// The owner's reactions that the model hasn't read. They stay on screen while the app reconnects.
    private var unreadReactions: [OCValue] = []
    /// What the owner just tapped, until OpenCode has it. Nil takes the emoji back.
    private var choosing: [OCReactionTarget: String?] = [:]
    /// Why the last emoji wasn't saved. A busy chat reads itself again at once, so it stays until the owner has seen it.
    @ObservationIgnored private(set) var reactionProblem: String?
    /// How long an emoji waits for a lost connection.
    @ObservationIgnored var reactionPatience = Duration.seconds(15)
    var reactions: OCReactions { .init(rows: timelineRows, waiting: unreadReactions, choosing: choosing) }

    /// A POST receipt and the two server collections can overlap for one refresh.
    /// Reconcile them when the inputs change, not when a waiting bubble is drawn.
    private(set) var visibleInbox: [OCQueuedPrompt] = []
    @ObservationIgnored private(set) var visibleInboxHistoryScans = 0

    private func noteNativeMessages() {
        noteVisibleInbox()
        noteCorrections()
    }

    private func noteVisibleInbox() {
        guard !inbox.isEmpty || !accepted.isEmpty else {
            if !visibleInbox.isEmpty { visibleInbox = [] }
            return
        }
        visibleInboxHistoryScans &+= 1
        var seen = Set(currentTranscriptRows.lazy.map(\.id))
        var items = inbox.filter { $0["sessionID"] == .null || $0["sessionID"].string == id }
            .compactMap { OCQueuedPrompt(raw: $0, scopeID: client.api.scopeID) }.filter { seen.insert($0.id).inserted }
        items += accepted.filter { seen.insert($0.id).inserted }
        if visibleInbox != items { visibleInbox = items }
    }
    var permissions: [OCValue] = []
    var forms: [OCValue] = []
    @ObservationIgnored var taskBoardFilters: OCTaskBoardFilters?
    #if os(macOS)
    @ObservationIgnored weak var macLasso: OCMacLasso?
    @ObservationIgnored var lassoActivityIsCurrent: () -> Bool = { false }
    #endif
    var composer = OCDraftFile() {
        didSet {
            if oldValue.text != composer.text { dictation.edited(composer.text) }
            noteDelivery()
        }
    }
    let composerKeys = OCReplyTyping()
    var lastComposerKeystroke: ContinuousClock.Instant? { composerKeys.lastKey }

    func pressedComposerKey() { composerKeys.pressed() }
    var artifactDraft: OCDraftFile.ArtifactDraft {
        get { composer.artifactDraft ?? .init() }
        set {
            guard !draftReadFailed else { return }
            composer.artifactDraft = newValue == .init() ? nil : newValue
            saveDraftSoon()
        }
    }
    private(set) var artifactDraftNotice: String?
    /// The draft also changes with every letter. What only asks about a delivery must not redraw for that.
    private(set) var pendingDelivery: OCOutgoing?
    private(set) var waitingDeliveries: [OCOutgoing] = []
    private var mayBeAdmittingHold = false
    @ObservationIgnored private var localBubbleCache: [String: OCMessage] = [:]
    private var pendingDeliveryID: String? { pendingDelivery?.id ?? waitingDeliveries.first?.id }
    var awaitsDelivery: Bool { pendingDeliveryID != nil }
    var dictation = OCDictation() { didSet { watchDictation() } }
    /// The kept recording needs its Retry and Discard bar while no issue alert is up.
    var showsKeptDictationBar: Bool { !deactivated && dictation.control.canRetry && dictation.issue == nil }
    var error: String?
    private(set) var draftReadFailed = false
    private var draftBackupFailed = false
    var draftFile: URL { draftWriter.file }
    var draftSaveNotice: String? {
        if draftReadFailed, draftBackupFailed {
            return String(localized: "This device couldn’t verify a backup. The saved draft hasn’t been replaced.")
        }
        if draftReadFailed { return String(localized: "The saved draft couldn’t be opened. It hasn’t been changed.") }
        if draftWriter.checkpointFailed { return Self.draftWriteError }
        return nil
    }
    enum AttachmentSource: Equatable { case files, photos, paste }
    private(set) var attachmentError: (message: String, source: AttachmentSource)?
    var deliveryError: String?
    /// The automatic delivery retries are still running for the pending message.
    private(set) var deliveryRetrying = false
    /// The retries have gone on long enough that the message needs its own explanation and controls.
    private(set) var deliveryRetryIsSlow = false
    var loaded = false
    var connected = false
    private var sendingID: String?
    var sending: Bool { sendingID != nil }
    private var confirmingStoppedDelivery = false
    /// OpenCode's own messages were shown, even if there were none. A saved copy comes too late then.
    @ObservationIgnored private var hasLiveMessages = false

    private(set) var takingBack = false
    private(set) var sendingHeldNow = false
    /// An incomplete native range between two portions that are already on screen.
    /// `older` always pages from the newest range, not from the start of the stale prefix.
    struct HistoryGap: Equatable {
        let id: String
        var before: String
        let earlierCursor: String?
        let verified: Bool
    }
    private(set) var historyGaps: [HistoryGap] = []
    private(set) var historyGapGeneration = 0
    /// Move a boundary past rows excluded by the timeline's deletion mask.
    func projectedHistoryGaps(in visibleRows: [OCMessage]) -> [String: String] {
        let gaps = historyGaps
        guard !gaps.isEmpty else { return [:] }
        let visible = Set(visibleRows.map(\.id))
        let boundaries = Dictionary(uniqueKeysWithValues: gaps.map { ($0.before, $0.id) })
        var projected: [String: String] = [:], pending: String?
        for row in transcriptRows {
            if let boundary = boundaries[row.id] { pending = boundary }
            if let boundary = pending, visible.contains(row.id) {
                projected[row.id] = boundary
                pending = nil
            }
        }
        return projected
    }

    /// When the latest range is entirely hidden, keep its earlier-page action
    /// after the retained prefix rather than losing it with the missing anchor.
    func trailingHistoryGap(in projection: [String: String]) -> String? {
        guard let gap = historyGaps.last?.id, !projection.values.contains(gap) else { return nil }
        return gap
    }

    var contiguousHistory: [OCMessage] {
        guard let boundary = historyGaps.last?.before,
              let start = rows.firstIndex(where: { $0.id == boundary }) else { return rows }
        return Array(rows[start...])
    }

    var older: String?
    var paging = false
    private(set) var olderError: String?
    private var lastReplyFollowUpMessageID: String?
    private var resolvedTaskOffers: Set<String>
    @ObservationIgnored private let resolvedTaskOffersKey: String
    private enum ReplyTaskPrompt: Equatable { case missing, admitted }
    private var replyTaskPrompts: [String: ReplyTaskPrompt] = [:]
    @ObservationIgnored private var readingTaskPrompt: [String: UInt64] = [:]
    @ObservationIgnored var offerStyle: @MainActor () -> OCOfferStyle = { .standard }
    @ObservationIgnored var replyTaskLocationGuard: (@MainActor (String) async -> OCTaskLaunch.ReceiptReadGuard?)?
    var outgoingStyle: OCOfferStyle {
        session.isSidebarChannel && session.archivedAt == nil ? offerStyle() : .off
    }
    var waitingForUser: Bool { !permissions.isEmpty || !forms.isEmpty }
    var working: Bool { connected && active.contains(id) }

    /// Projection only. Native history still owns the text and the finish.
    var liveBackgroundStep: String? {
        guard !snapshotTimedOut,
              !inbox.contains(where: Self.steersReply), !accepted.contains(where: { Self.steersReply($0.raw) }) else { return nil }
        let rows = transcriptRows
        if let finishedBackgroundStep, connected, active.contains(id),
           closedTurnEnd > 0 || !transcriptStartMayBeMissing {
            let open = rows[closedTurnEnd...]
            let gap = historyGaps.last?.before
            if !open.contains(where: { $0.id == gap }),
               OCInternalMessages.quietTurn(in: open)?.rows.last?.id == finishedBackgroundStep {
                return finishedBackgroundStep
            }
        }
        guard let step = Self.openAssistant(in: rows),
              active.contains(id) || awaitingCachedActivity || writingMessages.contains(step.id) else { return nil }
        return step.id
    }

    // Set only when this connection saw the native reply finish while the
    // turn was active. Merely loading a settled tail does not hold it.
    private var finishedBackgroundStep: String?

    var transcriptStartMayBeMissing: Bool {
        older != nil || (!hasLiveMessages && (!awaitingCachedActivity || transcriptRows.count >= Self.historyLimit) && !loaded)
    }

    private static func openAssistant(in rows: [OCMessage]) -> OCMessage? {
        OCInternalMessages.openAssistant(in: rows)
    }

    private static func ownerInput(_ row: OCMessage) -> Bool {
        OCInternalMessages.ownerInput(row)
    }

    private static func steersReply(_ row: OCValue) -> Bool {
        OCMessage.sentByOwner(row) && !OCQueuedPrompt.marksHold(row)
    }

    private enum BackgroundRelease: Equatable { case provisional, permanent }

    private func releaseBackgroundText(steeredBy updated: [OCMessage]? = nil, inbox: [OCValue] = [],
                                       stopped: BackgroundRelease? = nil, before step: String? = nil) {
        let queuedSteer = inbox.contains(where: Self.steersReply)
        if queuedSteer { provisionalBackgroundReleases.removeAll() }
        guard let step = step ?? liveBackgroundStep else { return }
        let steered = queuedSteer ||
            (updated.flatMap { messages in
                messages.firstIndex(where: { $0.id == step }).map {
                    messages.dropFirst($0 + 1).prefix { $0.type != "idle" }.contains(where: Self.ownerInput)
                }
            } ?? false)
        guard steered || stopped != nil else { return }
        let parts = OCInternalMessages.pendingWords(in: rows, liveStep: step, hasEarlier: transcriptStartMayBeMissing,
                                                   gaps: Set(historyGaps.map(\.before)))
        if steered || stopped == .permanent {
            provisionalBackgroundReleases[step] = nil
        } else {
            let newlyReleased = parts.subtracting(releasedBackgroundParts)
            if !newlyReleased.isEmpty { provisionalBackgroundReleases[step, default: []].formUnion(newlyReleased) }
        }
        releasedBackgroundParts.formUnion(parts)
        if finishedBackgroundStep == step { finishedBackgroundStep = nil }
    }

    private func confirmProvisionalBackgroundReleases(in rows: [OCMessage]) {
        guard !provisionalBackgroundReleases.isEmpty else { return }
        for (step, parts) in provisionalBackgroundReleases {
            guard let index = rows.lastIndex(where: { $0.id == step }),
                  rows[index].raw["error"] == .null, rows[index].retryAttempt == nil else {
                provisionalBackgroundReleases[step] = nil
                continue
            }
            guard let boundary = rows[(index + 1)...].first(where: { $0.type == "idle" || Self.ownerInput($0) }) else { continue }
            provisionalBackgroundReleases[step] = nil
            if boundary.type == "idle", boundary.outcome == "succeeded", quietTurns.endsQuietTurn(step) {
                releasedBackgroundParts.subtract(parts)
            }
        }
    }

    var directory: String { session.directory ?? "" }
    var runningChildren: Int { childSessions.filter { active.contains($0.id) }.count }
    /// The folders a connected service's question for this conversation can wait in.
    var questionFolders: Set<String> {
        OCServiceQuestion.folders(of: session, helpers: childSessions.filter { active.contains($0.id) })
    }
    var canSend: Bool {
        canSend(composer)
    }
    /// A moved dictation belongs to a normal open draft, not an archived, editing or visitor-feedback one.
    var canAcceptSpokenDraft: Bool {
        canReplaceComposer && session.archivedAt == nil
            && composer.editing == nil && composer.visitorFeedback == nil
    }

    private var hasSavedDictationForComposer: Bool {
        (composer.editing != nil || composer.replyTo != nil) && OCKeptRecording.hasChatRecording(profile: profile, sessionID: id)
    }

    var visitorDictationKey: [String]? {
        composer.visitorFeedback.map { review in
            [review.artifactID] + review.quotes.flatMap { [$0.comment.publicationID, $0.comment.release ?? "", $0.id] }
        }
    }

    func acceptsDictation(for place: OCKeptRecording.Place) -> Bool {
        !deactivated && !draftReadFailed && session.archivedAt == nil
            && place.profile == profile && place.sessionID == id && !place.isNewTask
            && place.correctionID == composer.editing?.correction.messageID && place.visitorReview == visitorDictationKey
    }

    func canRecoverDictation(for place: OCKeptRecording.Place) -> Bool {
        !importing && !draftReopenedBeforeSave && acceptsDictation(for: place)
    }
    func savedRecordingCheckpoint(_ id: UUID) -> OCKeptRecording.Checkpoint? {
        guard !draftReopenedBeforeSave else { return nil }
        return composer.recordingCheckpoints?.first { $0.recording == id }
    }
    func waitingForTranscript(in draft: OCDraftFile) -> Bool {
        !transcribing.isEmpty && draft.files.contains { transcribing.contains($0.id) }
    }
    private func canSend(_ draft: OCDraftFile) -> Bool {
        !deactivated && !draftReadFailed && !importing && !waitingForTranscript(in: draft) && !draft.isEmpty
            && (draft.editing == nil || draft.hasWords)
            && !dictation.control.canRetry
    }
    var importing: Bool { pendingAttachments > 0 }
    private var pendingAttachments = 0
    // No app caller enables Hold. Before shipping controls, make the saved outbox safe to
    // downgrade and make mixed-client Stop safe: older apps steer saved pending drafts and
    // can resume an inbox containing a Hold.
    private let holdEnabled: Bool

    var canHold: Bool {
        holdEnabled && canSend && composer.editing == nil && composer.visitorFeedback == nil
            && stopping.isEmpty && working && session.archivedAt == nil
            && !dictation.needsDraft && !composer.text.hasPrefix("/")
    }
    /// Recordings in the draft whose words are still being read.
    private(set) var transcribing: Set<UUID> = []
    @ObservationIgnored private var transcriptIssue: String?
    @ObservationIgnored private var transcriptions: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let draftWriter: OCDraftWriter
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var draftSaveGeneration = UUID()
    @ObservationIgnored private var draftReopenedBeforeSave = false
    /// Replies that are being written now, from the first word on. History reads still own everything else.
    @ObservationIgnored private var writing: [OCWrittenText: String] = [:]
    private var writingMessages = Set<String>()
    private(set) var releasedBackgroundParts = Set<String>()
    @ObservationIgnored private var provisionalBackgroundReleases: [String: Set<String>] = [:]
    private var awaitingCachedActivity = false
    /// Texts that are complete while their reply goes on. History only marks the reply as a whole.
    private var finishedTexts: [OCWrittenText: String] = [:]
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var replyPromptTask: (epoch: UInt64, task: Task<Void, Never>)?
    @ObservationIgnored private var decisionReads: [OCPushRequest.Kind: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var missedDecisionLists = Set<OCPushRequest.Kind>()
    var hasMissedDecisionLists: Bool { !missedDecisionLists.isEmpty }
    @ObservationIgnored private var olderTask: Task<Bool, Never>?
    @ObservationIgnored private var olderPages = 0
    @ObservationIgnored private var queued = false
    private(set) var snapshotTimedOut = false
    @ObservationIgnored private var questionClosure: Task<Void, Never>?
    @ObservationIgnored private var questionClosureRetry: Task<Void, Never>?
    @ObservationIgnored private var historyEpoch: UInt64 = 0
    @ObservationIgnored private var needsOlderCursor = false
    @ObservationIgnored private var connectionEpoch: UInt64 = 0
    /// Something other than the newest messages may have changed since the last read.
    @ObservationIgnored var needsWholePage = true
    @ObservationIgnored private var deactivated = false
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retryID: UUID?
    @ObservationIgnored private var retryGraceTask: Task<Void, Never>?
    @ObservationIgnored private let deliveryGrace: Duration
    @ObservationIgnored private let retryDelays: [Double]
    @ObservationIgnored private var retrying = false
    @ObservationIgnored private var questionRetry: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var modelAdmission: AsyncStream<Void>?
    @ObservationIgnored private var modelPreferences: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var stopping: Set<Bool> = []
    @ObservationIgnored private var resumingWaiting = false
    /// Spend a snapshot wake on a waiting head, not on an open connection alone.
    @ObservationIgnored private var deliverySnapshotWake: (epoch: UInt64, messageID: String)?
    @ObservationIgnored private let readActivity: (@MainActor () async throws -> Set<String>)?
    @ObservationIgnored var onDeliverySettled: (@MainActor (String) -> Void)?
    var hasPendingDelivery: Bool { sending || awaitsDelivery }
    private func noteDelivery() {
        let waiting = composer.queued ?? []
        // A lost receipt is not proof a Hold is absent, even in a snapshot that has not seen it.
        let admittingHold = (composer.pending?.delivery == .queue && composer.pending?.holdRejected != true)
            || composer.unconfirmedHolds?.isEmpty == false || waiting.contains { $0.delivery == .queue }
        if mayBeAdmittingHold != admittingHold { mayBeAdmittingHold = admittingHold }
        guard pendingDelivery != composer.pending || waitingDeliveries != waiting else { return }
        if pendingDelivery != composer.pending { pendingDelivery = composer.pending }
        if waitingDeliveries != waiting { waitingDeliveries = waiting }
        localBubbleCache = localBubbleCache.filter { id, _ in
            pendingDelivery?.id == id || waiting.contains { $0.id == id }
        }
        noteCorrections()
    }

    var localPrompts: [OCOutgoing] {
        let pending = pendingDelivery.map { [$0] } ?? []
        let outgoing = (pending + waitingDeliveries).filter { !$0.isCommand }
        guard !outgoing.isEmpty else { return [] }
        let native = visibleInbox
        return outgoing.filter { item in
            !transcriptRows.contains { confirms($0, item) }
                && !native.contains { confirmsInbox($0.raw, item) }
        }
    }

    var transcriptInbox: [OCQueuedPrompt] {
        let native = visibleInbox
        guard native.contains(where: { $0.raw["sessionID"] == .null }) else { return native }
        let local = localPrompts
        // An incomplete echo cannot settle delivery or draw a duplicate alongside the saved draft.
        return native.filter { item in
            item.raw["sessionID"] != .null || !local.contains {
                $0.id == item.id && $0.sentText == item.raw["payload"]["text"].string
            }
        }
    }

    func localMessage(_ item: OCOutgoing) -> OCMessage? {
        if let cached = localBubbleCache[item.id] { return cached }
        let message = item.localMessage
        localBubbleCache[item.id] = message
        return message
    }
    /// Work on the draft can finish after its message box goes away.
    var awaitsQuestionClosure: Bool { composer.admittedQuestionIDs?.isEmpty == false }
    var needsOffscreenDeliveryReads: Bool { pendingDelivery != nil || awaitsQuestionClosure }

    var isNeeded: Bool {
        hasPendingDelivery || awaitsQuestionClosure || takingBack || sendingHeldNow || modelChanges.desired != nil || !modelPreferences.isEmpty ||
            projectRouting.inFlight != nil || projectRouting.problem != nil ||
            dictation.needsDraft || importing || attachmentError != nil || calls > 0 || !choosing.isEmpty || reactionProblem != nil
    }

    var canChangeModel: Bool { !deactivated }

    func startProjectRouting(model: OCModelReference, agent: String?, save: @escaping @MainActor () async throws -> OCFile?,
                             accept: @escaping @MainActor (OCSession) -> Void) {
        guard !deactivated else { return }
        projectRouting.start(expected: session, client: OCModelClient(api: client.api), model: model, agent: agent,
                             save: save, accept: accept)
    }

    func retryProjectRouting() {
        if !deactivated { projectRouting.retry() }
    }

    @discardableResult
    func saveModelChanges(
        using write: @escaping @MainActor (OCSessionModelChanges.Choice, OCSession) async throws -> OCSession,
        settled: @escaping @MainActor (OCSessionModelChanges.Outcome) -> Void
    ) -> Task<Bool, Never>? {
        guard !deactivated, modelChanges.inFlight == nil else { return nil }
        let expected = session
        let admission = modelAdmission
        let task = Task {
            defer {
                modelChanges.inFlight = nil
                onDeliverySettled?(id)
            }
            if let admission {
                var ended = admission.makeAsyncIterator()
                _ = await ended.next()
            }
            guard let result = await modelChanges.save(session: expected, isCurrent: {
                !Task.isCancelled && !deactivated && session.directory == expected.directory &&
                    session.workspaceID == expected.workspaceID
            }, using: write) else { return false }
            settled(result)
            return result.failure == nil
        }
        modelChanges.inFlight = task
        return task
    }

    /// Project preferences finish even if another chat opens, but not after leaving the server.
    func saveModelPreferences(_ write: @escaping @MainActor () async -> Void) {
        guard !deactivated else { return }
        let ticket = UUID()
        modelPreferences[ticket] = Task {
            defer {
                modelPreferences[ticket] = nil
                onDeliverySettled?(id)
            }
            if !Task.isCancelled { await write() }
        }
    }
    /// Live voice calls that talk with this conversation or wait for its answer. One can still be ending.
    @ObservationIgnored var calls = 0
    private static let historyLimit = 60
    /// What an event in a conversation that is already on screen costs. Everything older is settled by then.
    private static let newestLimit = 20
    private static let maxBridgePages = 4
    /// How much one look back brings in, and how far it goes for it.
    private static let earlierMessages = 10
    static let maxEarlierPages = 20
    /// When nobody asked, a short look keeps the app's data use low.
    static let unaskedPages = 3
    static let openingFillPages = 12
    private static let reconnecting = "Reconnecting to confirm delivery…"
    private static let savedWaiting = "Waiting for a connection. Your message is saved on this device."
    private static let stillOffline = "Still offline. Your message is saved on this device."
    nonisolated static let unavailableQuote = OCError("The original message isn’t available.")
    private static let stopped = "Stopped trying."
    private static let unconfirmedHold = "Couldn’t confirm that OpenCode held this message. This device is keeping the draft without sending it again."
    private static let draftWriteError = String(localized: "This device couldn’t save the unsent draft.")
    private static let skillWithDraftError = "Choose Edit to send the skill and your message separately."

    init(client: OCSessionClient, session: OCSession, profile: String, enableHoldForFixture: Bool = false,
         readActivity: (@MainActor () async throws -> Set<String>)? = nil,
         deliveryGrace: Duration = .seconds(5), retryDelays: [Double] = [1, 2, 4, 8, 15, 30]) {
        self.client = client
        self.profile = profile
        self.session = session
        messageDeletions = .scoped(api: client.api, session: session)
        holdEnabled = enableHoldForFixture
        self.deliveryGrace = deliveryGrace
        self.retryDelays = retryDelays
        voiceCaptions = Self.voiceWriter(client: client, session: session)
        self.readActivity = readActivity
        id = session.id
        draftWriter = OCDraftWriter.scoped(to: OCDraftFile.path(profile: profile, id: session.id), profile: profile)
        let offerKey = Self.taskOfferDefaultsKey(profile: profile, sessionID: session.id)
        resolvedTaskOffersKey = offerKey
        resolvedTaskOffers = Set(UserDefaults.ocProfile(profile).stringArray(forKey: offerKey) ?? [])
        openDraft()
        watchDeletionProjection()
        noteDelivery()
        watchDictation()
    }

    @discardableResult
    private func openDraft() -> Bool {
        let opening: OCDraftWriter.Opening
        do { opening = try draftWriter.open() }
        catch {
            draftReadFailed = true
            return false
        }
        // A failed open isn't repaired by the file disappearing. Keep the guard until a draft can be read.
        if draftReadFailed, opening.draft == nil { return false }
        draftReadFailed = false
        draftBackupFailed = false
        draftReopenedBeforeSave = opening.awaitingDisk
        if let stored = opening.draft { restoreDraft(stored, awaitingDisk: opening.awaitingDisk) }
        return true
    }

    private func restoreDraft(_ stored: OCDraftFile, awaitingDisk: Bool) {
        var saved = stored
        if let pending = saved.pending, pending.delivery == .queue, !holdEnabled || pending.holdRejected != true {
            saved.keepUnconfirmedHold(pending)
            saved.pending = nil
        }
        if !holdEnabled, let waiting = saved.queued, waiting.contains(where: { $0.delivery == .queue }) {
            // Do not advance a Hold from an experimental build into the shared pending slot.
            for item in waiting where item.delivery == .queue { saved.keepUnconfirmedHold(item) }
            let ordinary = waiting.filter { $0.delivery != .queue }
            saved.queued = ordinary.isEmpty ? nil : ordinary
        }
        composer = saved
        if saved != stored || (!holdEnabled && saved.heldReturn != nil) {
            if awaitingDisk { flushDraft() } else { saveDraft() }
        }
        if !composer.text.contains(where: { !$0.isWhitespace }) { composer.mentionedAgents = nil }
        if !hasSavedDictationForComposer { composer.dropUnused() }
        if composer.pending?.isCommand == true {
            deliveryError = composer.pending?.selectedSkillHasDraft == true
                ? Self.skillWithDraftError : "Check command history before sending this again."
        } else if composer.pending?.delivery == .queue {
            deliveryError = "OpenCode did not hold this message. Edit it to return it to your draft."
        } else if composer.pending?.stopped == true {
            deliveryError = Self.stopped
        } else if composer.pending?.retryBlocked == true {
            deliveryError = "Check this message before sending it again."
        } else if composer.pending?.resumesOnConnection == true {
            deliveryError = Self.savedWaiting
        }
    }

    @discardableResult
    func retryOpeningDraft() -> Bool {
        guard !deactivated, draftReadFailed, openDraft() else { return false }
        transcribeRecordings()
        if waitsForConnection {
            // The draft can become readable after the connection is already
            // healthy. Do not wait for another event to check its receipt.
            Task { [weak self] in await self?.synchronize(waitForDecisions: false) }
        } else {
            scheduleRetry()
        }
        return true
    }

    func retryDraft() {
        if draftReadFailed { retryOpeningDraft() }
        else if draftWriter.checkpointFailed { flushDraft() }
    }

    @discardableResult
    func startFreshDraft() -> Bool {
        guard !deactivated, draftReadFailed else { return false }
        // Prefer the original if the storage became readable since the notice appeared.
        if retryOpeningDraft() { return false }
        do { _ = try draftWriter.keepUnreadableDraft() }
        catch {
            draftBackupFailed = true
            return false
        }
        draftBackupFailed = false
        draftReadFailed = false
        return true
    }

    private func watchDeletionProjection() {
        messageDeletions.onProjectionChanged = { [weak self] in
            guard let self, !deactivated else { return }
            noteCorrections()
            onDeletionProjectionChanged?()
        }
    }

    private func watchDictation() {
        dictation.onSettled = { [weak self] in
            guard let self else { return }
            onDeliverySettled?(id)
        }
    }

    private static func voiceWriter(client: OCSessionClient, session: OCSession) -> OCLiveTranscriptWriter? {
        guard session.workspaceID == nil, let directory = session.directory, !directory.isEmpty else { return nil }
        return OCLiveTranscriptWriter(api: client.api, directory: directory)
    }

    /// Show the conversation as this device last saw it. `loaded` stays false,
    /// so replies, decisions and activity still wait for OpenCode.
    func restore(messages: [OCMessage], children: [OCSession], deletedMessages: OCMessageDeletionCopy? = nil) {
        if let deletedMessages {
            guard deletedMessages.matches(session) else { return }
            // Even if native history got here first, the matching disk mask
            // can fill an unknown visibility state but cannot replace a receipt.
            let mask = messageDeletions.maskVersion
            messageDeletions.restoreMask(deletedMessages.removedIDs)
            if messageDeletions.maskVersion != mask, !currentTranscriptRows.isEmpty { noteCorrections() }
        }
        guard !loaded, !hasLiveMessages, rows.isEmpty else { return }
        awaitingCachedActivity = true
        rows = messages
        if !publishedLiveChildren { childSessions = children }
    }

    var historyVisibilityReady: Bool {
        !loadingConversationCopy || messageDeletions.revision != nil
    }

    /// Native rows may arrive before the saved copy's deletion mask. Keep
    /// them with that read rather than evicting or publishing them unfiltered.
    var keepsHistoryUntilCopyLoaded: Bool { !historyVisibilityReady && !rows.isEmpty }

    func beginLoadingConversationCopy() {
        chosePositionDuringCopyRead = false
        loadingConversationCopy = true
    }

    func keepCurrentTranscriptPosition() {
        if loadingConversationCopy { chosePositionDuringCopyRead = true }
    }

    func finishLoadingConversationCopy(_ copy: OCConversationCopy?) {
        guard loadingConversationCopy else { return }
        if !deactivated, let copy, copy.id == id {
            // Until now nobody can have read anything, also when the server was faster than this device.
            if !chosePositionDuringCopyRead, (!loaded || !historyVisibilityReady),
               readingPlace == nil, transcriptEndMessage == nil {
                readingPlace = copy.readingPlace
                transcriptEndMessage = copy.readingPlace == nil ? copy.transcriptEndMessage : nil
            }
            if readingPlace != nil { transcriptEndMessage = nil }
            restore(messages: copy.messages.compactMap { try? OCMessage(raw: $0) },
                    children: copy.children.compactMap { try? OCSession(raw: $0) }, deletedMessages: copy.deletedMessages)
        }
        loadingConversationCopy = false
        if !deactivated { onDeletionProjectionChanged?() }
    }

    var deletedMessageCopy: OCMessageDeletionCopy? {
        .init(session: session, removedIDs: messageDeletions.removedIDs)
    }

    /// For every letter. Take the latest value when the typing window closes.
    func saveDraftSoon() {
        guard !deactivated, !draftReadFailed, draftSave == nil else { return }
        draftSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flushDraft()
        }
    }

    @discardableResult
    func saveDraft() -> Bool { commitDraft(composer) }

    private enum DraftTransition { case keepComposer, editComposer, replaceComposer, submitComposer }

    private var canReplaceComposer: Bool {
        !deactivated && !draftReadFailed && !importing && !dictation.ownsDraft
    }

    private var composerInUse: String {
        dictation.control.canRetry
            ? String(localized: "Try again or discard the kept recording before switching drafts.")
            : String(localized: "Finish what you’re adding to your draft before switching drafts.")
    }

    /// Storage and publication are one ownership handoff. A receipt or a retry
    /// can update the outbox while the composer is busy; it cannot claim the box.
    @discardableResult
    private func commitDraft(_ next: OCDraftFile, _ transition: DraftTransition = .keepComposer) -> Bool {
        if transition == .keepComposer, !next.hasSameMessage(as: composer) { return false }
        if transition == .replaceComposer {
            guard canReplaceComposer else { error = composerInUse; return false }
            dictation.discardQuietTake()
        } else if transition == .submitComposer {
            // Sending this same draft can be what finally saves its recorded words.
            guard !dictation.busy, dictation.delivery == nil, !dictation.control.canRetry else { return false }
        }
        var next = next
        let checkpoint = dictation.checkpoint(for: next.text)
        next.recordingCheckpoints = OCKeptRecording.checkpoints(next.recordingCheckpoints, adding: checkpoint)
        guard saveDraft(next, checkpoint: checkpoint) else { return false }
        if composer != next { composer = next }
        return true
    }

    func writeVisitorFeedback(_ text: String) throws {
        guard canReplaceComposer else { throw OCError(composerInUse) }
        var next = composer
        try next.prepareVisitorFeedback(text)
        guard commitDraft(next, .replaceComposer) else { throw OCError("This device couldn’t save the draft.") }
    }

    func writeVisitorFeedback(_ batch: OCVisitorFeedbackBatch) throws {
        guard !draftReadFailed else { throw OCError("This device couldn’t open the existing draft in the owning chat.") }
        guard canReplaceComposer else { throw OCError(composerInUse) }
        var next = composer
        try next.prepareVisitorFeedback(batch)
        guard commitDraft(next, .replaceComposer) else { throw OCError("This device couldn’t save the draft.") }
    }

    /// Leaving a chat or scene submits the latest value immediately, without blocking navigation.
    func flushDraft(beforeClosing: Bool = false) {
        guard !deactivated, !draftReadFailed else { return }
        // Recovery must learn which words are on disk before cancellation releases the recording.
        // If saving fails, still accept the ordinary checkpoint so it can be retried.
        if beforeClosing, dictation.hasUnsavedPreview, saveDraft() { return }
        let generation = nextDraftSave()
        var draft = composer
        let checkpoint = dictation.checkpoint(for: draft.text)
        let checkpoints = OCKeptRecording.checkpoints(draft.recordingCheckpoints, adding: checkpoint)
        draft.recordingCheckpoints = checkpoints
        draftWriter.enqueue(draft, recovery: parkedTakeBack(in: draft)) { [weak self] result in
            guard let self, self.draftSaveGeneration == generation else { return }
            if self.reportDraftSave(result, synchronous: false) {
                self.draftReopenedBeforeSave = false
                if self.composer.recordingCheckpoints != checkpoints { self.composer.recordingCheckpoints = checkpoints }
                self.dictation.draftWasSaved(checkpoint)
            }
        }
    }

    /// Delivery, dictation handoff and visitor acknowledgement depend on the write having succeeded.
    private func saveDraft(_ draft: OCDraftFile, checkpoint: OCKeptRecording.Checkpoint?) -> Bool {
        guard !deactivated, !draftReadFailed else { return false }
        _ = nextDraftSave()
        let result = draftWriter.commit(draft, recovery: parkedTakeBack(in: draft))
        guard reportDraftSave(result) else { return false }
        draftReopenedBeforeSave = false
        dictation.draftWasSaved(checkpoint)
        return true
    }

    private func nextDraftSave() -> UUID {
        draftSave?.cancel()
        draftSave = nil
        let generation = UUID()
        draftSaveGeneration = generation
        return generation
    }

    @discardableResult
    private func reportDraftSave(_ result: OCDraftWriter.WriteResult, synchronous: Bool = true) -> Bool {
        if result.archiveFailed {
            // Keep the original property and allow ordinary draft saves even if the extra copy failed.
            error = "This device kept the held draft but couldn’t make a separate recovery copy."
        }
        if case .failure = result.saved {
            if synchronous { error = Self.draftWriteError }
            return false
        }
        if error == Self.draftWriteError { error = nil }
        return true
    }

    private func parkedTakeBack(in draft: OCDraftFile) -> OCParkedTakeBack? {
        guard !holdEnabled, let held = draft.heldReturn else { return nil }
        return OCParkedTakeBack(sessionID: id, observedProjectID: session.projectID,
                                observedLocation: session.raw["location"], draft: held)
    }

    func beginAttachment() {
        guard !deactivated, !draftReadFailed else { return }
        pendingAttachments += 1
    }

    func beginPastedAttachment() -> Bool {
        // The dictation still owes the draft a send after its last words arrive.
        guard !deactivated, !draftReadFailed, !dictation.sending, dictation.delivery == nil else { return false }
        beginAttachment()
        return true
    }

    func finishAttachment() {
        guard pendingAttachments > 0 else { return }
        pendingAttachments -= 1
        if !importing { onDeliverySettled?(id) }
    }

    func leaveQuote() {
        guard composer.replyTo != nil || composer.editing != nil, canReplaceComposer,
              !hasSavedDictationForComposer else { return }
        var next = composer
        next.dropUnused()
        if next != composer { commitDraft(next, .replaceComposer) }
    }

    /// Removing the quote from the message being typed is an edit to that
    /// message, not a change of composer owner, even while Send is finishing.
    func removeQuote() {
        var next = composer
        next.replyTo = nil
        if next != composer { commitDraft(next, .editComposer) }
    }

    func removeVisitorFeedback() {
        guard composer.visitorFeedback != nil else { return }
        var next = composer
        next.visitorFeedback = nil
        commitDraft(next, .replaceComposer)
    }

    func appendMovedDictation(_ words: String) -> Bool {
        guard canAcceptSpokenDraft else { return false }
        var next = composer
        var live = OCLiveDraft()
        guard let text = live.apply(words, to: next.text) else { return false }
        next.text = text
        return commitDraft(next, .replaceComposer)
    }

    /// Opens a sent message in the message box, always as the owner last corrected it.
    func edit(_ message: OCMessage) {
        guard !deactivated, !messageDeletions.removedIDs.contains(message.id) else { return }
        guard canReplaceComposer else { error = composerInUse; return }
        let version = newest(message)
        let localCorrections = Set(((pendingDelivery.map { [$0] } ?? []) + waitingDeliveries)
            .filter { $0.correction != nil }.map(\.id))
        if localCorrections.contains(version.id) {
            error = String(localized: "An earlier edit is still waiting to send. Send it or edit that one first.")
            return
        }
        var next = composer
        next.edit(version)
        commitDraft(next, .replaceComposer)
    }

    func cancelEdit() {
        guard composer.editing != nil else { return }
        var next = composer
        next.endEditing()
        commitDraft(next, .replaceComposer)
    }

    /// Answering another message puts an edit away first.
    @discardableResult
    func reply(to quote: OCReplyTo) -> Bool {
        guard !deactivated, !draftReadFailed, composer.visitorFeedback == nil,
              composer.editing?.draft.visitorFeedback == nil else { return false }
        // The message already chosen at Send owns its quote until the last words arrive.
        var next = composer
        if dictation.sending {
            next.replyAfterSend = quote
            return next == composer || commitDraft(next)
        }
        next.endEditing()
        next.replyTo = quote
        next.replyAfterSend = nil
        return next == composer || commitDraft(next, .replaceComposer)
    }

    private func newest(_ message: OCMessage) -> OCMessage {
        var version = message, seen: Set<String> = [message.id]
        while let id = corrections[version.id], seen.insert(id).inserted {
            let candidate = timelineRows.last { $0.id == id } ?? visibleInbox.first { $0.id == id }?.ownerMessage
                ?? localPrompts.first { $0.id == id }.flatMap(localMessage)
            guard let candidate, let edit = OCCorrection.displayEdit(candidate),
                  let words = version.ownText, edit.matches(words) else { break }
            version = candidate
        }
        return version
    }

    /// Rebuild from visible versions when history or its deletion mask changes.
    private func noteCorrections() {
        var next: [String: String] = [:]
        let removed = messageDeletions.removedIDs
        func note(_ row: OCValue) {
            guard let old = OCCorrection.replaced(by: row), let id = row["id"].string,
                  !removed.contains(id), !removed.contains(old), OCMessage.sentByOwner(row) else { return }
            next[old] = id
        }
        for row in currentTranscriptRows where row.type == "user" { note(row.raw) }
        inbox.forEach(note)
        accepted.forEach { note($0.raw) }
        for item in (pendingDelivery.map { [$0] } ?? []) + waitingDeliveries {
            if let correction = item.correction, !removed.contains(item.id), !removed.contains(correction.messageID) {
                next[correction.messageID] = item.id
            }
        }
        if corrections != next { corrections = next }
    }

    func failAttachment(_ error: Error, from source: AttachmentSource) {
        guard !deactivated else { return }
        let fallback: String = switch source {
        case .files: "Couldn’t read one of the selected files."
        case .photos: "Couldn’t load a selected photo."
        case .paste: "Couldn’t read the pasted file."
        }
        attachmentError = ((error as? OCError)?.errorDescription ?? fallback, source)
    }

    func dismissAttachmentError() {
        attachmentError = nil
        onDeliverySettled?(id)
    }

    func attach(_ files: [OCComposeFile]) {
        guard !deactivated, !draftReadFailed else { return }
        composer.files += files
        flushDraft()
        for file in files { transcribe(file) }
    }

    func removeFile(_ id: UUID) {
        transcriptions[id]?.cancel()
        transcribing.remove(id)
        composer.files.removeAll { $0.id == id }
        flushDraft()
    }

    /// Reads the words in an attached recording. Does nothing for other files.
    func transcribe(_ fileID: UUID) {
        if let file = composer.files.first(where: { $0.id == fileID }) { transcribe(file) }
    }

    private func transcribe(_ file: OCComposeFile) {
        let fileID = file.id
        guard !deactivated, transcriptions[fileID] == nil, file.isRecording, file.transcript == nil else { return }
        let transcriber = OCRecordingTranscriber(client: OCTranscriptionClient(api: client.api))
        let directory = directory
        transcribing.insert(fileID)
        if let transcriptIssue, error == transcriptIssue { error = nil }
        transcriptIssue = nil
        transcriptions[fileID] = Task {
            defer {
                transcriptions[fileID] = nil
                transcribing.remove(fileID)
            }
            do {
                let transcript = try await transcriber.transcript(of: file, directory: directory)
                guard !Task.isCancelled, composer.includeTranscript(transcript, for: fileID) else { return }
                flushDraft()
            } catch {
                guard !Task.isCancelled else { return }
                transcriptIssue = (error as? LocalizedError)?.errorDescription ?? "Couldn’t transcribe \(file.name)."
                self.error = transcriptIssue
            }
        }
    }

    func appear() async {
        // Leaving the conversation stops this work, and the draft keeps the recording.
        transcribeRecordings()
        await synchronize(reconcileChildren: true)
        guard !deactivated, !Task.isCancelled else { return }
        scheduleRetry()
        transcribeRecordings()
        await checkUnconfirmedHolds()
    }

    private func transcribeRecordings() {
        for file in composer.files { transcribe(file) }
        for file in composer.editing?.draft.files ?? [] { transcribe(file) }
    }

    func cancelSnapshot() {
        connectionEpoch &+= 1
        needsWholePage = true
        needsChildrenSnapshot = true
        childRead?.cancel()
        childRead = nil
        childRetryDelay?.cancel()
        childRetryDelay = nil
        childSnapshotRead?.cancel()
        childSnapshotRead = nil
        changesDuringChildSnapshot.removeAll()
        changedChildren.removeAll()
        syncTask?.cancel()
        syncTask = nil
        replyPromptTask?.task.cancel()
        replyPromptTask = nil
        queued = false
        // Words can be missed from here on, and OpenCode doesn't send them again.
        writing.removeAll()
        if !writingMessages.isEmpty { writingMessages.removeAll() }
    }

    // MARK: Words as they are written

    func beginText(_ text: OCWrittenText) {
        writing[text] = ""
        if !writingMessages.contains(text.messageID) { writingMessages.insert(text.messageID) }
    }

    /// OpenCode sends the whole text once more when it's complete.
    func finishText(_ text: OCWrittenText, _ words: String) {
        finishedTexts[text] = words
        guard writing[text] != nil else { return }
        writing[text] = words
    }

    /// False when these words can't be placed, so the conversation has to be read again.
    func append(_ words: String, to text: OCWrittenText) -> Bool {
        guard let known = writing[text] else { return false }
        // Kept even while the conversation is still loading, so the first read shows them.
        let written = known + words
        writing[text] = written
        guard loaded, connected,
              let index = currentTranscriptRows.lastIndex(where: { $0.id == text.messageID }) else { return false }
        let current = currentTranscriptRows[index]
        // History owns settled text. An unfinished text delta cannot add a receipt or settle a re-share.
        guard current.finish == nil, current.raw["error"] == .null else { return true }
        guard let row = current.showing(written, at: text.ordinal) else { return false }
        guard current != row else { return true }
        currentTranscriptRows[index] = row
        if index < closedTurnEnd { quietRevision &+= 1 }
        if index != currentTranscriptRows.count - 1 { reportBeforeTail = nil }
        if index == currentTranscriptRows.count - 1, keepsTranscriptPlace(current, after: row, ordinal: text.ordinal) {
            liveTranscriptTail = row
        } else {
            transcriptRevision &+= 1
            if liveTranscriptTail != nil { liveTranscriptTail = nil }
        }
        return true
    }

    /// Whether OpenCode has written all of this text, so it won't change any more. Its reply can still be running tools,
    /// or writing its next text.
    func hasFinished(_ part: OCMessagePart, of message: OCMessage) -> Bool {
        guard message.type == "assistant", part.type == "text" else { return false }
        if message.finish != nil || message.raw["time"]["streamed"] != .null { return true }
        let texts = nativeParts(of: message).filter { $0.type == "text" }
        guard let ordinal = texts.firstIndex(where: { $0.id == part.id }) else { return false }
        // The last words can arrive just after the news that they are the last.
        return finishedTexts[.init(messageID: message.id, ordinal: ordinal)] == part.text
    }

    /// Finish receipts and edit targets refer to native parts. A masked slot
    /// still exists in history, though the view must not offer a bubble for it.
    func nativeParts(of message: OCMessage) -> [OCMessagePart] {
        let parts = message.parts
        guard parts.contains(where: { $0.raw == .null }) else { return parts }
        return transcriptRows.last(where: { $0.id == message.id })?.parts ?? parts
    }

    private func keepsTranscriptPlace(_ before: OCMessage, after: OCMessage, ordinal: Int) -> Bool {
        let parts = before.parts
        // Prose before a tool can become the name of a folded note. The last
        // part cannot be such a note, but first readable words still open a row.
        guard let last = parts.last, last.type == "text", parts.filter({ $0.type == "text" }).count == ordinal + 1,
              let next = after.parts.last,
              let oldWords = before.words(in: last), let newWords = after.words(in: next) else { return false }
        // Folding can remove the first text part. A later control prefix could
        // then suppress the whole displayed reply even while the native row is readable.
        guard !parts.dropLast().contains(where: {
            $0.transcriptText?.drop(while: \.isWhitespace).first == "<"
        }) else { return false }
        // The close of a task title, or the end of the linkable preview, can
        // change which earlier report this prose links to.
        if transcriptChildren.isEmpty { return true }
        if !OCTranscriptChildIndex.canLinkReport(in: oldWords) && !OCTranscriptChildIndex.canLinkReport(in: newWords) { return true }
        if let reportBeforeTail { return !reportBeforeTail }
        let hasReport = OCTranscriptChildIndex.mayLinkReport(beforeTailOf: currentTranscriptRows, after: historyGaps.last?.before)
        reportBeforeTail = hasReport
        return !hasReport
    }

    /// A history read can finish after newer words have already arrived.
    private func withWrittenText(_ messages: [OCMessage]) -> [OCMessage] {
        if !finishedTexts.isEmpty {
            let settled = Set(messages.filter { $0.finish != nil }.map(\.id))
            let open = finishedTexts.filter { !settled.contains($0.key.messageID) }
            if open.count != finishedTexts.count { finishedTexts = open }
        }
        guard !writing.isEmpty else { return messages }
        var result = messages
        var settled = Set<String>()
        for (text, words) in writing {
            guard let index = result.lastIndex(where: { $0.id == text.messageID }) else { continue }
            if result[index].finish != nil {
                writing[text] = nil
                settled.insert(text.messageID)
            } else if let row = result[index].showing(words, at: text.ordinal) {
                result[index] = row
            }
        }
        if !settled.isEmpty { writingMessages.subtract(settled) }
        return result
    }

    func markDisconnected() {
        messageDeletions.invalidate()
        releaseBackgroundText(stopped: .provisional)
        if finishedBackgroundStep != nil { finishedBackgroundStep = nil }
        awaitingCachedActivity = false
        cancelSnapshot()
        clearDecisionLists()
        if snapshotTimedOut { snapshotTimedOut = false }
        questionRetry?.cancel()
        questionClosureRetry?.cancel()
        questionClosureRetry = nil
        let admitted = replyTaskPrompts.filter { $0.value == .admitted }
        if replyTaskPrompts != admitted { replyTaskPrompts = admitted }
        if connected { connected = false }
        if !active.isEmpty { active = [] }
        // Losing the connection doesn't make an admitted owner message unsent.
        let confirmed = inbox.filter { $0["type"] == "user" && OCMessage.sentByOwner($0) }
        if inbox != confirmed { inbox = confirmed }
    }

    func deactivate() {
        guard !deactivated else { return }
        flushDraft(beforeClosing: true)
        deactivated = true
        modelChanges.inFlight?.cancel()
        projectRouting.inFlight?.cancel()
        modelPreferences.values.forEach { $0.cancel() }
        markDisconnected()
        cancelRetry()
        sendTask?.cancel()
        olderTask?.cancel()
        for task in transcriptions.values { task.cancel() }
        onDeliverySettled = nil
        dictation.cancel()
    }

    private func activity() async throws -> Set<String> {
        if let readActivity { return try await readActivity() }
        return Set(try await client.active().keys)
    }

    private func children() async throws -> [OCSession] {
        var output: [OCSession] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            // The messages are on screen by now.
            let page = try await client.list(parentID: id, cursor: cursor, limit: OCSessionClient.wholeList,
                                             waiting: false, requireComplete: true)
            output += page.rows.filter { $0.parentID == id }
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw OCError("OpenCode repeated a page of child sessions.") }
        } while cursor != nil
        guard Set(output.map(\.id)).count == output.count else { throw OCError("OpenCode repeated child sessions.") }
        return output
    }

    /// A board read may already have the announced child. Otherwise read just
    /// that session (including archived children, which the board omits).
    func childChanged(_ id: String) {
        guard !deactivated else { return }
        _ = noteChildChange(id)
        childRetryDelay?.cancel()
        guard childRead == nil else { return }
        let epoch = connectionEpoch
        childRead = Task { [weak self] in
            guard let self else { return }
            await readChangedChildren(epoch: epoch)
        }
    }

    private func noteChildChange(_ id: String) -> UUID {
        let version = UUID()
        changedChildren[id] = version
        if childSnapshotRead != nil { changesDuringChildSnapshot.insert(id) }
        return version
    }

    /// A start has an exact receipt even if the stream has not announced it
    /// yet. Keep its optimistic row until the native child read settles.
    func confirmStartedChild(_ id: String) async -> Bool {
        guard !deactivated else { return false }
        let epoch = connectionEpoch
        let version = noteChildChange(id)
        let update = await Self.childUpdate(id, client: client)
        guard !Task.isCancelled, epoch == connectionEpoch else { return false }
        guard changedChildren[id] == version else { return childIDs.contains(id) }
        if applyChildUpdate(update, id: id, version: version) { return true }
        childChanged(id)
        return false
    }

    @discardableResult
    func refreshChildren(reconcile: Bool = false) -> Task<Void, Never>? {
        if reconcile { needsChildrenSnapshot = true }
        guard !deactivated else { return nil }
        if let childSnapshotRead { return childSnapshotRead }
        guard needsChildrenSnapshot else { return nil }
        let epoch = connectionEpoch
        let task = Task { [weak self] in
            guard let self else { return }
            await readChildSnapshot(epoch: epoch)
        }
        childSnapshotRead = task
        return task
    }

    private func readChildSnapshot(epoch: UInt64) async {
        defer { if epoch == connectionEpoch { childSnapshotRead = nil } }
        var retry = 0
        while !Task.isCancelled, epoch == connectionEpoch, needsChildrenSnapshot {
            needsChildrenSnapshot = false
            changesDuringChildSnapshot = Set(changedChildren.keys)
            do {
                let snapshot = try await children()
                guard !Task.isCancelled, epoch == connectionEpoch else { return }
                // A named update may already be on screen by the time older
                // pages arrive. Only those names keep their current value.
                let pending = changesDuringChildSnapshot
                publishChildren(snapshot.filter { !pending.contains($0.id) }
                                + childSessions.filter { pending.contains($0.id) })
                retry = 0
            } catch {
                guard !Task.isCancelled, epoch == connectionEpoch else { return }
                needsChildrenSnapshot = true
                guard (try? await Task.sleep(for: .seconds(1 << min(retry, 5)))) != nil else { return }
                retry += 1
            }
        }
    }

    private enum ChildUpdate: Sendable { case present(OCSession), removed, retry }

    nonisolated private static func childUpdate(_ id: String, client: OCSessionClient) async -> ChildUpdate {
        do { return .present(try await client.session(id)) }
        catch let error as OCError where error.status == 404 { return .removed }
        catch { return .retry }
    }

    private func readChangedChildren(epoch: UInt64) async {
        defer {
            if epoch == connectionEpoch {
                childRead = nil
                childRetryDelay = nil
            }
        }
        var retries: [String: (attempt: Int, at: ContinuousClock.Instant)] = [:]
        while !Task.isCancelled, epoch == connectionEpoch, !changedChildren.isEmpty {
            let now = ContinuousClock.now
            let pending = changedChildren.filter { id, _ in retries[id].map { $0.at <= now } ?? true }
            if pending.isEmpty {
                guard let retryAt = changedChildren.keys.compactMap({ retries[$0]?.at }).min() else { return }
                // A new name wakes this wait, but does not restart another
                // child's backoff or cancel an in-flight session read.
                let delay = Task { try await Task.sleep(until: retryAt, clock: .continuous) }
                childRetryDelay = delay
                _ = await delay.result
                if epoch == connectionEpoch { childRetryDelay = nil }
                continue
            }
            var needed: [String] = []
            for (id, version) in pending {
                if let row = cachedChild?(id) {
                    _ = applyChildUpdate(.present(row), id: id, version: version)
                    retries[id] = nil
                } else { needed.append(id) }
            }
            let client = client
            await withTaskGroup(of: (String, ChildUpdate).self) { group in
                var ids = needed.makeIterator()
                func next() {
                    guard !Task.isCancelled, let id = ids.next() else { return }
                    group.addTask { (id, await Self.childUpdate(id, client: client)) }
                }
                for _ in 0..<4 { next() }
                while let (id, update) = await group.next() {
                    guard !Task.isCancelled, epoch == connectionEpoch else {
                        group.cancelAll()
                        return
                    }
                    if let version = pending[id], !applyChildUpdate(update, id: id, version: version) {
                        let attempt = retries[id]?.attempt ?? 0
                        retries[id] = (min(attempt + 1, 5), .now + .seconds(1 << attempt))
                    } else {
                        retries[id] = nil
                    }
                    next()
                }
            }
        }
    }

    private func applyChildUpdate(_ update: ChildUpdate, id: String, version: UUID) -> Bool {
        guard changedChildren[id] == version else { return true }
        let row: OCSession?
        switch update {
        case .present(let found):
            row = found.parentID == self.id ? (confirmChildView?(found) ?? found) : nil
        case .removed: row = nil
        case .retry: return false
        }
        publishedLiveChildren = true
        changedChildren[id] = nil
        if let index = childSessions.firstIndex(where: { $0.id == id }) {
            if let row {
                let previous = childSessions[index]
                guard row != previous else { return true }
                if previous.isSame(exceptCounters: row) {
                    // Keep the current usage and timestamps, but neither the
                    // membership nor the transcript's copy needs rebuilding.
                    updatingChildCounters = true
                    childSessions[index] = row
                    updatingChildCounters = false
                    #if os(macOS)
                    macLasso?.arrivals(in: self, history: rows, workers: childSessions, active: active)
                    #endif
                    // A child started from a reply can acquire its prompt after
                    // the session exists, even without a structural row change.
                    if row.startedByOwner, row.archivedAt == nil, replyTaskPrompts[row.id] != .admitted {
                        refreshReplyTaskPrompts()
                    }
                    return true
                }
            }
            var rows = childSessions
            if let row { rows[index] = row } else { rows.remove(at: index) }
            publishConfirmedChildren(rows)
        } else if let row {
            publishConfirmedChildren(childSessions + [row])
        }
        return true
    }

    private func activeHelperFolders(_ children: [OCSession]) -> [String: String] {
        Dictionary(children.filter { active.contains($0.id) }.map { ($0.id, $0.directory ?? directory) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func publishChildren(_ snapshot: [OCSession]) {
        publishedLiveChildren = true
        publishConfirmedChildren(snapshot.map { confirmChildView?($0) ?? $0 })
    }

    private func publishConfirmedChildren(_ rows: [OCSession]) {
        guard childSessions != rows else { return }
        let helpersChanged = activeHelperFolders(childSessions) != activeHelperFolders(rows)
        #if os(macOS)
        macLasso?.arrivals(in: self, history: self.rows, workers: rows, active: active)
        #endif
        childSessions = rows
        let epoch = connectionEpoch
        if helpersChanged {
            Task { [weak self] in
                guard let self, epoch == connectionEpoch, !Task.isCancelled else { return }
                await readServiceQuestions(epoch: epoch)
            }
        }
        refreshReplyTaskPrompts()
    }

    private func refreshReplyTaskPrompts() {
        let epoch = connectionEpoch
        if let current = replyPromptTask, current.epoch == epoch { return }
        replyPromptTask?.task.cancel()
        let task = Task { [weak self] in
            defer {
                if self?.replyPromptTask?.epoch == epoch { self?.replyPromptTask = nil }
            }
            guard let self, epoch == connectionEpoch, !Task.isCancelled else { return }
            await readReplyTaskPrompts(in: self.rows, epoch: epoch)
        }
        replyPromptTask = (epoch, task)
    }

    /// `afterEvent` reads only the newest messages when the connection has announced everything since the last read.
    func synchronize(afterEvent: Bool = false, reconcileChildren: Bool = false, waitForDecisions: Bool = true) async {
        guard !deactivated, !Task.isCancelled else { return }
        let decisions = refreshDecisionLists()
        if !afterEvent { needsWholePage = true }
        refreshChildren(reconcile: reconcileChildren)
        if let syncTask {
            queued = true
            await syncTask.value
        } else {
            // Cancelling one waiter does not cancel reconciliation needed by the others.
            let epoch = connectionEpoch
            let task = Task {
                defer { if self.connectionEpoch == epoch { self.syncTask = nil } }
                await self.readSnapshots()
            }
            syncTask = task
            await task.value
        }
        if waitForDecisions {
            for task in decisions { await task.value }
            if let current = replyPromptTask, current.epoch == connectionEpoch {
                await current.task.value
            }
        }
    }

    func shortenHistory() async throws {
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        let receipt = try await client.api.send("POST", OCSessionClient.path(id) + "/compact", body: [:])["data"]
        guard receipt["type"] == "compaction", receipt["sessionID"].string == id,
              let messageID = receipt["id"].string, !messageID.isEmpty else {
            throw OCError("OpenCode did not confirm shortening.")
        }
        // The receipt is an inbox item. Its history row can be missing until OpenCode starts it.
        let deadline = ContinuousClock.now + .seconds(300)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !deactivated else { throw CancellationError() }
            do {
                let row = try await client.message(id, messageID: messageID)
                guard row.type == "compaction" else { throw OCError("OpenCode did not confirm shortening.") }
                switch row.raw["status"].string {
                case "completed": return
                case "failed": throw OCError(row.raw["error"]["message"].string ?? "Couldn’t shorten earlier messages.")
                default: break
                }
            } catch let error as OCError where error.status == 404 {
                // It can still be waiting for its turn.
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw OCError("Couldn’t confirm that shortening finished.")
    }

    private func readMessages() async throws -> (OCHistoryPage, [OCValue]) {
        if hasPendingDelivery || !inbox.isEmpty || !accepted.isEmpty || !choosing.isEmpty {
            // Delivery promotes an item from inbox to history. Reading
            // history first can miss it in both during that transition.
            let pending = try await client.inbox(id)
            return (try await newestPage(), pending)
        }
        async let page = newestPage()
        async let pending = client.inbox(id)
        return try await (page, pending)
    }

    private func newestPage() async throws -> OCHistoryPage {
        // What is still being written has to be in the page, however much came after it.
        let open = Set(rows.suffix(Self.historyLimit).filter { !$0.isSettled }.map(\.id))
        if loaded, !needsWholePage, !needsOlderCursor, !hasPendingDelivery, accepted.isEmpty,
           open.isSubset(of: rows.suffix(Self.newestLimit / 2).map(\.id)) {
            let page = try await client.history(id, limit: Self.newestLimit)
            if !needsWholePage, page.next == nil || open.isSubset(of: page.rows.map(\.id)) { return page }
        }
        needsWholePage = false
        return try await client.history(id, limit: Self.historyLimit)
    }

    /// Native decision lists do not depend on history, inbox, activity or other chats.
    @discardableResult
    func refreshDecisionLists(onlyMissed: Bool = false) -> [Task<Void, Never>] {
        let kinds: [OCPushRequest.Kind] = [.permission, .form]
        return kinds.compactMap { kind in
            if onlyMissed && !missedDecisionLists.contains(kind) { return nil }
            return refreshDecisionList(kind)
        }
    }

    @discardableResult
    private func refreshDecisionList(_ kind: OCPushRequest.Kind) -> Task<Void, Never>? {
        guard !deactivated, !Task.isCancelled, session.archivedAt == nil else { return nil }
        if let existing = decisionReads[kind] { return existing.task }
        let read = UUID()
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let rows = try? await client.pendingDecisions(id, kind: kind)
            guard decisionReads[kind]?.id == read else { return }
            decisionReads[kind] = nil
            guard !Task.isCancelled, !deactivated, session.archivedAt == nil else { return }
            if let rows {
                missedDecisionLists.remove(kind)
                applyDecisionList(rows, kind: kind)
            } else {
                // Recover on the next stream event or heartbeat, without holding up reconnection.
                missedDecisionLists.insert(kind)
            }
        }
        decisionReads[kind] = (read, task)
        return task
    }

    private func applyDecisionList(_ rows: [OCValue], kind: OCPushRequest.Kind) {
        guard !deactivated, session.archivedAt == nil else { return }
        let pending = rows.filter { row in
            OCDecisionTarget(api: client.api, sessionID: id, item: row).isValid
                && (kind == .permission || OCFormData(raw: row).status == "pending")
        }
        switch kind {
        case .permission:
            if permissions != pending { permissions = pending }
        case .form:
            // Service questions name a folder, not this session. Their own reader owns them.
            let next = pending + forms.filter { $0["sessionID"].string == OCServiceQuestion.owner }
            if forms != next { forms = next }
        }
    }

    func applyNotificationDecisionList(_ rows: [OCValue], kind: OCPushRequest.Kind) {
        decisionReads.removeValue(forKey: kind)?.task.cancel()
        missedDecisionLists.remove(kind)
        applyDecisionList(rows, kind: kind)
    }

    func clearDecisionLists() {
        for read in decisionReads.values { read.task.cancel() }
        decisionReads.removeAll()
        missedDecisionLists.removeAll()
        if !permissions.isEmpty { permissions = [] }
        if !forms.isEmpty { forms = [] }
    }

    func nativeDecisionChanged(_ kind: OCPushRequest.Kind, closed request: String?) {
        // A GET started before a reply must never reinsert the just-closed card.
        decisionReads.removeValue(forKey: kind)?.task.cancel()
        if let request {
            switch kind {
            case .permission:
                if permissions.contains(where: { $0["id"].string == request }) {
                    permissions.removeAll { $0["id"].string == request }
                }
            case .form:
                if forms.contains(where: { $0["id"].string == request }) {
                    forms.removeAll { $0["id"].string == request }
                }
            }
        }
        refreshDecisionList(kind)
    }

    private func readSnapshots() async {
        repeat {
            queued = false
            let epoch = connectionEpoch
            let receipts = Set(accepted.map(\.id))
            do {
                async let running = activity()
                async let messages = readMessages()
                var opened: [OCMessage]?
                var openingActivity: Set<String>?
                var openingCleanup: Task<Void, Never>?
                if !loaded {
                    // The words show as soon as they arrive. Everything else fills in around them.
                    let (page, queuedInputs) = try await messages
                    guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                    // On reopening a live step, decide whether to hold its words
                    // before publishing that history. Settled history doesn't wait.
                    if hasPendingBackgroundWords(in: page) {
                        openingActivity = await confirmRunningAfterHistory(try? await running)
                    }
                    guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                    let history = try await reconcileHistory(page, epoch: epoch, activity: openingActivity, queuedInputs: queuedInputs)
                    guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                    opened = history
                    // Publish both places a sent message can appear before retiring its draft.
                    if inbox != queuedInputs { inbox = queuedInputs }
                    openingCleanup = confirmPublishedPrompt(in: queuedInputs, history: history)
                }
                let (status, (page, queuedInputs)) = try await (running, messages)
                guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                let currentActivity: Set<String>
                if let openingActivity {
                    currentActivity = openingActivity
                } else if opened == nil, !status.contains(id), hasPendingBackgroundWords(in: page) {
                    currentActivity = await confirmRunningAfterHistory(status) ?? status
                } else {
                    currentActivity = status
                }
                guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                let freshHistory = if let opened { opened } else {
                    try await reconcileHistory(page, epoch: epoch, activity: currentActivity, queuedInputs: queuedInputs)
                }
                guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                #if os(macOS)
                if let macLasso, active != currentActivity || macLasso.awaitsLaunchReceipts {
                    macLasso.arrivals(in: self, history: freshHistory, workers: childSessions, active: currentActivity)
                }
                macLasso?.activity(currentActivity.contains(id), in: id)
                #endif
                if active != currentActivity { active = currentActivity }
                if inbox != queuedInputs { inbox = queuedInputs }
                // Only a successful read started after admission replaces those receipts.
                if !receipts.isEmpty { accepted.removeAll { receipts.contains($0.id) } }
                let emoji = queuedInputs.filter(OCReactions.isReaction)
                if unreadReactions != emoji { unreadReactions = emoji }
                OCRecentReactions.update { $0.learn(from: rows) }
                let questionCleanup = confirmPublishedPrompt(in: queuedInputs, history: freshHistory) ?? openingCleanup
                if questionCleanup == nil { retryQuestionClosures() }
                guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                await readServiceQuestions(epoch: epoch)
                guard epoch == connectionEpoch, !Task.isCancelled else { continue }
                if !connected { connected = true }
                if !loaded { loaded = true }
                if error != reactionProblem { error = reactionProblem }
                if snapshotTimedOut { snapshotTimedOut = false }
                snapshotRevision &+= 1
                await confirmPendingByID(epoch: epoch)
                await questionCleanup?.value
                guard !Task.isCancelled, epoch == connectionEpoch else { continue }
                confirmUnconfirmedHolds(in: queuedInputs, history: freshHistory)
                await confirmTakeBack(in: queuedInputs, epoch: epoch)
                guard !Task.isCancelled, epoch == connectionEpoch else { continue }
                resumeWaitingDelivery(epoch: epoch)
                await readReplyTaskPrompts(in: rows, epoch: epoch)
            } catch {
                needsWholePage = true
                if !Task.isCancelled, epoch == connectionEpoch {
                    if (error as? URLError)?.code == .timedOut {
                        // Keep the last good snapshot. The stream will retry this read or report a lost connection.
                        if !snapshotTimedOut {
                            releaseBackgroundText(stopped: .permanent)
                            provisionalBackgroundReleases.removeAll()
                            if finishedBackgroundStep != nil { finishedBackgroundStep = nil }
                            snapshotTimedOut = true
                        }
                    } else {
                        markDisconnected()
                        self.error = OCServerSelection.explain(error)
                    }
                }
            }
        } while queued && !Task.isCancelled && !deactivated
    }

    /// A connected service's question names no conversation. A failed read keeps what is shown and is tried again,
    /// because no event follows while a question waits.
    private func readServiceQuestions(epoch: UInt64, attempt: Int = 0) async {
        if attempt == 0 { questionRetry?.cancel() }
        serviceQuestionRead &+= 1
        let read = serviceQuestionRead
        let calls = active.contains(id) ? OCServiceQuestion.waitingCalls(in: rows) : []
        let helpers = childSessions.filter { active.contains($0.id) }
        var questions: [OCValue] = []
        var failed = false
        // A service's tool has its service's name in front, so most steps need no extra read.
        if !helpers.isEmpty || calls.contains(where: { $0.contains("_") || $0.contains(".") }) {
            for folder in questionFolders.sorted() {
                let found = try? await client.forms(in: folder)
                guard !Task.isCancelled, epoch == connectionEpoch, read == serviceQuestionRead else { return }
                if let found {
                    let helping = helpers.contains { ($0.directory ?? directory) == folder }
                    questions += OCServiceQuestion.pick(from: found, calls: folder == directory ? calls : [], helping: helping, directory: folder)
                } else {
                    failed = true
                    questions += forms.filter {
                        $0["sessionID"].string == OCServiceQuestion.owner && $0["location"]["directory"].string == folder
                    }
                }
            }
        }
        let updated = forms.filter { $0["sessionID"].string != OCServiceQuestion.owner } + questions
        if forms != updated { forms = updated }
        guard failed, attempt < Self.questionRetries.count else { return }
        questionRetry = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.questionRetries[attempt])) != nil else { return }
            await self?.readServiceQuestions(epoch: epoch, attempt: attempt + 1)
        }
    }

    private static let questionRetries: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]

    private func hasPendingBackgroundWords(in page: OCHistoryPage) -> Bool {
        guard session.parentID == nil, let step = Self.openAssistant(in: page.rows),
              step.hasConversationContent else { return false }
        let context = page.next == nil ? page.rows : Self.merged(previous: contiguousHistory, recent: page.rows)
        return !OCInternalMessages.pendingWords(in: context, liveStep: step.id, hasEarlier: page.next != nil).isEmpty
    }

    /// Activity read before the page might predate the start of this step.
    /// Recheck an idle answer only for an unfinished, proven background step.
    private func confirmRunningAfterHistory(_ reported: Set<String>?) async -> Set<String>? {
        guard let reported, !reported.contains(id) else { return reported }
        return (try? await activity()) ?? reported
    }

    private func reconcileHistory(_ page: OCHistoryPage, epoch: UInt64, activity: Set<String>? = nil,
                                  queuedInputs: [OCValue] = []) async throws -> [OCMessage] {
        var tail = Self.prepend(page.rows, to: [])
        var next = page.next
        // Recover an invalid older cursor by finding the displayed beginning
        // in fresh native pages while keeping the existing rows available.
        let pagination = historyEpoch
        let repairedCursor = needsOlderCursor
        let wasLoaded = loaded
        // An old cache can contain only handoffs. It must not stop an opening read
        // before the conversation. A readable cache can keep an adjoining prefix.
        var known = wasLoaded || hasReadableHistory ? rows : []
        // A stale anchor needs enough reads to revisit the visible prefix.
        let visiblePages = repairedCursor ? contiguousHistory.count / Self.historyLimit : 0
        let anchors = Set(repairedCursor ? contiguousHistory.prefix(1).map(\.id) : known.map(\.id))
        var seen = Set<String>()
        func needsEarlierHistory() -> Bool {
            if tail.contains(where: { anchors.contains($0.id) }) { return false }
            // On reopening, a readable live page is enough even if it doesn't reach the cache.
            // Don't download all the work since the last visit just to join the two.
            let removed = messageDeletions.removedIDs
            return (wasLoaded && !anchors.isEmpty) || !tail.contains {
                !removed.contains($0.id) && $0.isReadableHistoryAnchor
            }
        }
        while let cursor = next, !tail.isEmpty, needsEarlierHistory(),
              seen.count < Self.maxBridgePages + visiblePages, seen.insert(cursor).inserted {
            let bridge = try await client.history(id, cursor: cursor, limit: Self.historyLimit)
            guard !Task.isCancelled, epoch == connectionEpoch else { return [] }
            guard pagination == historyEpoch else { queued = true; return [] }
            tail = Self.prepend(bridge.rows, to: tail)
            next = bridge.next
        }
        // Earlier messages can arrive while the pages above were read.
        if loaded { known = rows }
        let previousStart = known.first?.id
        let previousBoundary = historyGaps.last?.before ?? previousStart
        var gaps = historyGaps
        let recent: [OCMessage]
        var cursor = next
        let tailIDs = Set(tail.map(\.id))
        if next == nil || known.isEmpty {
            // A complete native read can confirm that a row was removed.
            gaps = []
            recent = tail
        } else if let overlap = known.firstIndex(where: { tailIDs.contains($0.id) }) {
            let prefix = known[..<overlap]
            let prefixIDs = Set(prefix.map(\.id))
            let overlapID = known[overlap].id
            gaps.removeAll { !prefixIDs.contains($0.before) && $0.before != overlapID }
            if gaps.last?.before == overlapID, let start = tail.first?.id {
                gaps[gaps.count - 1].before = start
            }
            recent = Self.prepend(Array(prefix), to: tail)
            let updatedBoundary = gaps.last?.before ?? recent.first?.id
            if wasLoaded && !repairedCursor && previousBoundary == updatedBoundary {
                cursor = older
            }
        } else if let left = known.last, let right = tail.first {
            // A page limit is not evidence of deletion. Keep what the reader already
            // had, but don't pretend the two ends are consecutive native history.
            gaps.append(.init(id: left.id, before: right.id, earlierCursor: older,
                              verified: wasLoaded && !repairedCursor))
            historyGapGeneration &+= 1
            recent = Self.prepend(known, to: tail)
        } else {
            recent = known
        }
        let stepBeforeSnapshot = liveBackgroundStep
        let updated = withWrittenText(recent)
        needsOlderCursor = false
        if previousStart != updated.first?.id || older != cursor || gaps != historyGaps { historyEpoch &+= 1 }
        // The activity and text in this snapshot must become visible together.
        let stopped = activity?.contains(id) == false
        var finishing: String?
        if let step = stepBeforeSnapshot, let boundary = OCInternalMessages.replyBoundary(in: updated) {
            let sameReply = boundary.id == step
            let canonicalFinish = sameReply && boundary.finish == "stop" && boundary.plainReplyText == nil &&
                OCNormalizedReply(boundary).hasCanonicalQuietSuffix
            let stoppedWriting = stopped && (canonicalFinish || Self.openAssistant(in: updated)?.id == step)
            let failedIdle = finishedBackgroundStep == step && boundary.type == "idle" && boundary.outcome != "succeeded"
            releaseBackgroundText(steeredBy: updated, inbox: queuedInputs,
                                  stopped: failedIdle ? .permanent : stoppedWriting ? .provisional : nil, before: step)
            if canonicalFinish, connected, !snapshotTimedOut,
               (activity ?? active).contains(id), !queuedInputs.contains(where: Self.steersReply) {
                finishing = step
            }
        }
        if finishedBackgroundStep != finishing { finishedBackgroundStep = finishing }
        if historyGaps != gaps { historyGaps = gaps }
        if older != cursor { older = cursor }
        if let activity, active != activity { active = activity }
        awaitingCachedActivity = false
        hasLiveMessages = true
        reconcileTranscriptRows(updated)
        if !provisionalBackgroundReleases.isEmpty, queuedInputs.contains(where: Self.steersReply) {
            provisionalBackgroundReleases.removeAll()
        }
        confirmProvisionalBackgroundReleases(in: updated)
        return tail
    }

    nonisolated static func merged(previous: [OCMessage], recent: [OCMessage]) -> [OCMessage] {
        OCHistoryPage.merge(previous: previous, recent: recent)
    }

    nonisolated static func prepend(_ earlier: [OCMessage], to later: [OCMessage]) -> [OCMessage] {
        OCHistoryPage.prepend(earlier, to: later)
    }

    func loadQuotedMessage(_ messageID: String) async throws {
        guard historyVisibilityReady, !messageDeletions.removedIDs.contains(messageID) else { throw Self.unavailableQuote }
        var retriedRepair = false
        while !rows.contains(where: { $0.id == messageID }) {
            try Task.checkCancellation()
            guard !deactivated, older != nil || olderTask != nil else { throw Self.unavailableQuote }
            let start = older
            let repaired = await loadOlder()
            try Task.checkCancellation()
            if older == start, !rows.contains(where: { $0.id == messageID }) {
                guard repaired, !retriedRepair else { throw Self.unavailableQuote }
                retriedRepair = true
            }
        }
        guard !messageDeletions.removedIDs.contains(messageID) else { throw Self.unavailableQuote }
    }

    var needsOpeningHistory: Bool {
        let removed = messageDeletions.removedIDs
        return contiguousHistory.lazy.filter { !removed.contains($0.id) && $0.isReadableBackfillMessage }
            .prefix(OCLaunchSnapshot.readableTarget).count < OCLaunchSnapshot.readableTarget
    }

    enum EarlierRead {
        case requested
        case opening(@MainActor () -> Bool)
    }

    /// Reads earlier pages until there is something new to read. Background steps fill whole pages of a busy
    /// chat and aren't shown in it, so one page alone can look as if nothing happened.
    /// `ready` runs just before rows go in above what is on screen. Returns true when a rejected cursor was repaired.
    @discardableResult
    func loadOlder(pages: Int = OCThread.maxEarlierPages, mode: EarlierRead = .requested,
                   ready: @escaping @MainActor () async -> Void = {}) async -> Bool {
        if let olderTask {
            // Someone who asks while a short look runs still gets a full one.
            olderPages = max(olderPages, pages)
            return await olderTask.value
        }
        guard older != nil, !deactivated else { return false }
        olderError = nil
        paging = true
        olderPages = pages
        // The pull that asks for this can end before the pages are here.
        let task = Task {
            defer { paging = false; olderTask = nil }
            return await readOlder(mode: mode, ready: ready)
        }
        olderTask = task
        return await task.value
    }

    private func readOlder(mode: EarlierRead, ready: @MainActor () async -> Void) async -> Bool {
        var found = 0, reads = 0
        while reads < olderPages, let cursor = older, !Task.isCancelled {
            if case let .opening(filling) = mode, olderPages == Self.openingFillPages {
                guard connected, filling(), needsOpeningHistory else { break }
            } else if found >= Self.earlierMessages { break }
            reads += 1
            let epoch = historyEpoch
            let connection = connectionEpoch
            do {
                let page = try await client.history(id, cursor: cursor, limit: Self.historyLimit)
                guard !Task.isCancelled, connection == connectionEpoch else { return false }
                guard page.next != cursor else { throw OCError("OpenCode repeated a page of earlier messages.") }
                await ready()
                guard !Task.isCancelled else { return false }
                // The beginning moved while this was read, so read from the new one.
                guard epoch == historyEpoch else {
                    if connected { continue }
                    return false
                }
                if connection != connectionEpoch, connected { return false }
                let known = Set(rows.map(\.id))
                let removed = messageDeletions.removedIDs
                found += page.rows.count { !known.contains($0.id) && !removed.contains($0.id) && $0.hasConversationContent }
                readEarlierPage(page.rows, next: page.next)
                // The page is good, but there is nothing to read the next one from.
                if connection != connectionEpoch, !connected { return false }
                await readReplyTaskPrompts(in: page.rows, epoch: connection)
            } catch {
                guard !Task.isCancelled else { return false }
                guard epoch == historyEpoch, connection == connectionEpoch else {
                    if connected { continue }
                    return false
                }
                if (error as? OCError)?.status == 400 {
                    older = nil
                    needsOlderCursor = true
                    historyEpoch &+= 1
                    await synchronize()
                    return !Task.isCancelled && connection == connectionEpoch && !needsOlderCursor && older != nil
                } else {
                    olderError = OCServerSelection.explain(error)
                }
                return false
            }
        }
        return false
    }

    private func readEarlierPage(_ page: [OCMessage], next: String?) {
        let current = rows
        var resultingCursor = next
        let updated: [OCMessage]
        if let gap = historyGaps.last, let boundary = current.firstIndex(where: { $0.id == gap.before }) {
            let prefix = Array(current[..<boundary])
            let later = Self.prepend(page, to: Array(current[boundary...]))
            let pageIDs = Set(page.map(\.id))
            if next == nil {
                // A complete walk can confirm the retained range is gone.
                updated = later
                historyGaps = []
            } else if let overlap = prefix.firstIndex(where: { pageIDs.contains($0.id) }) {
                updated = Self.merged(previous: prefix, recent: later)
                // A page can cover more than one gap. Only the still retained
                // boundaries in its prefix remain unverified.
                let overlapID = prefix[overlap].id
                let retained = Set(prefix[...overlap].map(\.id))
                historyGaps.removeLast()
                let preceding = historyGaps.last
                historyGaps.removeAll { !retained.contains($0.before) }
                if historyGaps.last?.before == overlapID, let first = later.first?.id {
                    historyGaps[historyGaps.count - 1].before = first
                }
                let oldBeginning = preceding?.before ?? prefix.first?.id
                let newBeginning = historyGaps.last?.before ?? updated.first?.id
                if gap.verified, preceding?.id == historyGaps.last?.id, oldBeginning == newBeginning {
                    resultingCursor = gap.earlierCursor
                }
            } else {
                updated = Self.prepend(prefix, to: later)
                if let first = later.first?.id { historyGaps[historyGaps.count - 1].before = first }
            }
        } else {
            updated = Self.prepend(page, to: current)
        }
        historyEpoch &+= 1
        reconcileTranscriptRows(updated)
        if older != resultingCursor { older = resultingCursor }
    }

    @discardableResult
    func submit(delivery: OCDelivery = .steer) async -> Bool {
        guard delivery != .queue || !Task.isCancelled else { return false }
        let submission = submitDraft(delivery: delivery)
        await submission.delivery?.value
        return submission.saved
    }

    /// Dictation has handed its words off once the message is on disk, not when OpenCode answers.
    func submitDictatedDraft() -> Bool { submitDraft().saved }

    /// Sends the draft as it stands when the last dictated words arrive. Edits made after Send
    /// (typing, removing an attachment, paste or quote) belong to this message, and none of it stays behind.
    func submitDictatedDraft(text: String) -> Bool {
        var draft = composer
        draft.text = text
        // What the owner added to another draft, and the current queue, stays exactly once.
        return submit(draft, keeping: draft.withoutMessage).saved
    }

    /// A caller that kept the chosen draft still sends the live composer, so edits made while the
    /// last words arrive are never dropped and the old draft is never left in the box.
    func submitDictatedDraft(_ captured: OCDraftFile, text: String) -> Bool {
        submitDictatedDraft(text: text)
    }

    func submitDraft(delivery: OCDelivery = .steer) -> (saved: Bool, delivery: Task<Void, Never>?) {
        dictation.discardQuietTake()
        let unchangedEdit = composer.editing?.isUnchanged(in: composer) == true
        let result = submit(composer, keeping: composer.withoutMessage, delivery: delivery)
        if result.saved, !unchangedEdit { dictation.draftWasSent() }
        return result
    }

    /// Admit the tutorial's first message through the real outgoing queue
    /// without replacing a draft that the owner already had in this chat.
    func submitTutorialMessage(_ text: String, requiring model: OCModelReference? = nil) -> String? {
        guard !hasPendingDelivery else { return nil }
        var message = OCDraftFile()
        message.text = text
        let id = OCSessionClient.newMessageID()
        guard submit(message, keeping: composer, messageID: id, requiring: model).saved,
              composer.pending?.id == id else { return nil }
        return id
    }

    private func submit(_ message: OCDraftFile, keeping remainder: OCDraftFile,
                        delivery: OCDelivery = .steer, messageID: String? = nil,
                        requiring requestedModel: OCModelReference? = nil) -> (saved: Bool, delivery: Task<Void, Never>?) {
        guard delivery == .queue ? canHold : canSend(message) else { return (false, nil) }
        let transition: DraftTransition = messageID == nil ? .submitComposer : .keepComposer
        if let correction = message.editing?.correction, messageDeletions.removedIDs.contains(correction.messageID) {
            // Another device can delete the source while this edit is open.
            error = Self.unavailableQuote.errorDescription
            return (false, nil)
        }
        if message.editing?.isUnchanged(in: message) == true {
            guard commitDraft(remainder, transition) else { return (false, nil) }
            return (true, nil)
        }
        var draft = message
        draft.joinPastesToCommand()
        var visitorFeedback = draft.visitorFeedback
        visitorFeedback?.note = OCSentText.joined((draft.pastes ?? []).map(\.text), draft.text)
        // A command has no place for a quote. A correction is never one.
        let command = draft.editing == nil && visitorFeedback == nil && draft.text.hasPrefix("/")
        var saved = remainder
        if hasPendingDelivery, command, draft.text.split(whereSeparator: \.isWhitespace) == ["/stop"], draft.files.isEmpty {
            // A control must be able to interrupt current work without waiting behind a prompt.
            guard commitDraft(saved, transition) else { return (false, nil) }
            return (true, Task {
                guard !deactivated else { return }
                await stop()
            })
        }
        let model = !command || OCOutgoing.standaloneCommand(in: draft.text) == nil
            ? requestedModel ?? modelChanges.desired
            : nil
        let questions = visitorFeedback != nil || delivery == .queue || (command && OCOutgoing.standaloneCommand(in: draft.text) != nil)
            ? [] : OCSessionClient.agentQuestions(in: forms)
        let item = OCOutgoing(id: messageID ?? OCSessionClient.newMessageID(), text: visitorFeedback?.note ?? draft.text, files: draft.files,
                              mentionedAgents: visitorFeedback == nil ? draft.mentionsInText : nil,
                              selectedSkillHasDraft: draft.selectedSkillHasDraft,
                              selectedCommand: draft.selectedCommand, offers: visitorFeedback == nil ? outgoingStyle : OCOfferStyle.off,
                              replyTo: command || visitorFeedback != nil ? nil : draft.replyTo,
                              pastes: visitorFeedback == nil ? draft.pastes : nil,
                              correction: draft.editing?.correction, kept: draft.editing?.kept,
                              delivery: delivery == .queue ? .queue : nil,
                              requiredModel: model?.native, questionIDs: questions.isEmpty ? nil : questions,
                              visitorFeedback: visitorFeedback)
        saved.enqueue(item)
        guard commitDraft(saved, transition) else { return (false, nil) }
        #if os(macOS)
        if !command, visitorFeedback == nil, !item.sentText.isEmpty, syncTask == nil, !snapshotTimedOut, lassoActivityIsCurrent() {
            macLasso?.sent(item.id, in: self)
        } else if macLasso?.chat == id {
            macLasso?.stop()
        }
        #endif
        return (true, startTransmit(item))
    }

    private var showsReplyFollowUps: Bool {
        !deactivated && offerStyle() != .off && session.isSidebarRoot && session.archivedAt == nil && loaded
    }

    func canTakeBack(_ prompt: OCQueuedPrompt) -> Bool {
        holdEnabled && connected && !deactivated && !draftReadFailed && !takingBack && !sendingHeldNow && !hasPendingDelivery && !dictation.needsDraft
            && composer.isEmpty && composer.replyTo == nil
            && (composer.heldReturn == nil || composer.heldReturn?.id == prompt.id)
            && client.ownsHeldPrompt(prompt, in: id)
            && visibleInbox.contains { matchesHold($0, prompt) }
    }

    private func matchesHold(_ live: OCQueuedPrompt, _ shown: OCQueuedPrompt) -> Bool {
        client.ownsHeldPrompt(live, in: id) && live.id == shown.id
            && live.raw["time"]["created"] == shown.raw["time"]["created"]
            && live.raw["payload"]["text"] == shown.raw["payload"]["text"]
    }

    func canSendHeldNow(_ prompt: OCQueuedPrompt) -> Bool {
        holdEnabled && connected && !working && !waitingForUser && !deactivated && stopping.isEmpty
            && !sending && !takingBack && !sendingHeldNow
            && session.archivedAt == nil && composer.heldReturn?.id != prompt.id
            && client.ownsHeldPrompt(prompt, in: id)
            && visibleInbox.contains { matchesHold($0, prompt) }
    }

    func sendHeldNow(_ prompt: OCQueuedPrompt) async {
        guard canSendHeldNow(prompt), !Task.isCancelled else { return }
        sendingHeldNow = true
        let epoch = connectionEpoch
        defer {
            sendingHeldNow = false
            onDeliverySettled?(id)
        }
        do {
            async let current = client.session(id)
            async let inputs = client.inbox(id)
            async let busy = client.active()
            let (session, live, active) = try await (current, inputs, busy)
            guard !deactivated, !Task.isCancelled, connected, epoch == connectionEpoch, stopping.isEmpty else { return }
            // Another client can still act after these reads. Stock arbitrates the PATCH and
            // any competing delivery or withdrawal on the existing ID; never fall back to POST.
            if session.archivedAt == nil, active[id] == nil,
               let fresh = live.compactMap({ OCQueuedPrompt(raw: $0, scopeID: client.api.scopeID) }).first(where: {
                   matchesHold($0, prompt)
               }) {
                try await client.steerHeldPrompt(fresh, in: id)
            }
            await synchronize()
        } catch {
            // A missing item, conflict or lost receipt can mean delivery or take-back won.
            // Refresh the source of truth without ever issuing another PATCH automatically.
            await synchronize()
            guard !deactivated, !Task.isCancelled else { return }
            if connected, visibleInbox.contains(where: { $0.id == prompt.id && $0.isHeld }) {
                self.error = "OpenCode still shows this message as held."
            }
        }
    }

    func takeBack(_ prompt: OCQueuedPrompt) async {
        guard canTakeBack(prompt) else { return }
        takingBack = true
        defer {
            takingBack = false
            onDeliverySettled?(id)
        }
        do {
            let epoch = connectionEpoch
            let current = try await client.inbox(id)
            guard !deactivated, !Task.isCancelled, epoch == connectionEpoch else { return }
            guard let fresh = current.compactMap({ OCQueuedPrompt(raw: $0, scopeID: client.api.scopeID) })
                .first(where: { matchesHold($0, prompt) }) else {
                await synchronize()
                return
            }
            if composer.heldReturn == nil {
                let draft = try await client.draftForHold(fresh, in: id)
                guard !deactivated, !Task.isCancelled, epoch == connectionEpoch else { return }
                // Keep the file bytes and words across a lost cancellation response or an app exit.
                var next = composer
                next.heldReturn = draft
                guard commitDraft(next) else { return }
            } else if draftReopenedBeforeSave, !saveDraft() {
                return
            }
            try await client.withdraw(id, inboxID: prompt.id)
            await synchronize()
            if !deactivated, composer.heldReturn?.id == prompt.id {
                self.error = "Couldn’t confirm that the message was taken back."
            }
        } catch {
            // The DELETE may have reached OpenCode. A read, not a new prompt, settles it.
            await synchronize()
            if !deactivated, composer.heldReturn != nil || visibleInbox.contains(where: { $0.id == prompt.id }) {
                self.error = "Couldn’t confirm that the message was taken back."
            }
        }
    }

    private func confirmTakeBack(in queuedInputs: [OCValue], epoch: UInt64) async {
        // Reconnect also runs with Hold disabled. Leave any saved experimental recovery
        // in place, separate from the current draft, regardless of what OpenCode has.
        guard holdEnabled, let draft = composer.heldReturn,
              !queuedInputs.contains(where: { $0["id"].string == draft.id }) else { return }
        // Stock returns 204 both when cancellation wins and when delivery already won.
        // Only a native MessageNotFound for this ID lets the app return it to the composer.
        let delivered: Bool
        do {
            _ = try await client.message(id, messageID: draft.id)
            delivered = true
        } catch let error as OCError where error.messageMissing {
            delivered = false
        } catch {
            if !deactivated, !Task.isCancelled, epoch == connectionEpoch {
                self.error = "Couldn’t confirm that the message was taken back."
            }
            return
        }
        guard !deactivated, !Task.isCancelled, epoch == connectionEpoch, composer.heldReturn?.id == draft.id else { return }
        var next = composer
        next.heldReturn = nil
        if !delivered { next.restoreHeld(draft) }
        commitDraft(next, delivered ? .keepComposer : .replaceComposer)
    }

    func replyFollowUps() -> OCReplyFollowUps? {
        guard showsReplyFollowUps, connected, error == nil, !working, !waitingForUser,
              !hasPendingDelivery, inbox.allSatisfy(OCReactions.isReaction), let suggestion = OCReplyFollowUps.latest(in: transcriptRows),
              suggestion.messageID != lastReplyFollowUpMessageID,
              !resolvedTaskOffers.contains(suggestion.messageID) else { return nil }
        return suggestion
    }

    /// Starting a separate task doesn't answer the latest turn. Keep each settled task offer at its own reply.
    func replyFollowUpsByMessage() -> [String: [OCReplyFollowUp]] {
        guard showsReplyFollowUps else { return [:] }
        let latest = replyFollowUps()
        var placed: [String: [OCReplyFollowUp]] = [:]
        if let latest { placed[latest.messageID] = latest.actions }
        let taskOffers = transcriptRows.compactMap { OCReplyFollowUps.offer(in: $0, requiringTask: true) }
        guard !taskOffers.isEmpty else { return placed }
        let children = Dictionary(transcriptChildren.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sent = Set(transcriptRows.lazy.filter { $0.type == "user" }.map(\.id))
        for offer in taskOffers {
            guard let task = offer.actions.first(where: { $0.kind == .task }) else { continue }
            let anchor = offer.messageID
            let child = task.taskSessionID(in: id, replyingTo: anchor)
            // Until OpenCode confirms the prompt slot is empty, don't offer a second start for a known child.
            let occupied = replyTaskPrompts[child] == .admitted || children[child].map {
                !$0.startedByOwner || $0.archivedAt != nil || replyTaskPrompts[child] != .missing
            } == true
            let answered = offer.actions.first(where: { $0.kind == .chat }).map {
                let receipt = $0.deliveryID(in: id, replyingTo: anchor)
                return pendingDeliveryID == receipt || accepted.contains { $0.id == receipt }
                    || sent.contains(receipt) || inbox.contains { $0["id"].string == receipt }
            } ?? false
            if occupied || answered || resolvedTaskOffers.contains(anchor) || anchor == lastReplyFollowUpMessageID {
                placed[anchor] = nil
            } else if latest?.messageID != anchor {
                placed[anchor] = offer.actions.filter { $0.kind == .task }
            }
        }
        return placed
    }

    var childrenForStartedRows: [OCSession] {
        transcriptChildren.filter { replyTaskPrompts[$0.id] != .missing }
    }

    private func readReplyTaskPrompts(in messages: [OCMessage], epoch: UInt64) async {
        guard showsReplyFollowUps, !childSessions.isEmpty else { return }
        let children = Dictionary(grouping: childSessions, by: \.id)
        for message in messages where !resolvedTaskOffers.contains(message.id) {
            guard !Task.isCancelled, epoch == connectionEpoch else { return }
            guard let offer = OCReplyFollowUps.offer(in: message, requiringTask: true),
                  let action = offer.actions.first(where: { $0.kind == .task }),
                  let proposal = OCProposedTask(reply: action, to: message, in: session),
                  case .reply(_, _, let launch) = proposal.source,
                  let matches = children[launch.sessionID], matches.count == 1, let task = matches.first,
                  task.startedByOwner, task.archivedAt == nil, replyTaskPrompts[launch.sessionID] != .admitted,
                  readingTaskPrompt[launch.sessionID] != epoch else { continue }
            let child = launch.sessionID
            readingTaskPrompt[child] = epoch
            defer { if readingTaskPrompt[child] == epoch { readingTaskPrompt[child] = nil } }
            do {
                guard let directory = task.directory, !directory.isEmpty,
                      let readable = await replyTaskLocationGuard?(directory), readable() else {
                    guard !Task.isCancelled, epoch == connectionEpoch else { return }
                    if replyTaskPrompts[child] == .missing { replyTaskPrompts[child] = nil }
                    continue
                }
                guard !Task.isCancelled, epoch == connectionEpoch else { return }
                guard childSessions.contains(where: {
                    $0.id == child && $0.directory == directory && $0.startedByOwner && $0.archivedAt == nil
                }), replyTaskPrompts[child] != .admitted else { continue }
                let prompt = try await launch.admittedPrompt(in: client, whileReadable: readable)
                guard !Task.isCancelled, epoch == connectionEpoch else { return }
                guard readable() else {
                    if replyTaskPrompts[child] == .missing { replyTaskPrompts[child] = nil }
                    continue
                }
                if let prompt {
                    for choice in offer.actions where choice.kind == .task {
                        let recovery = OCReplyTaskRecovery(api: client.api, profile: profile, messageID: message.id,
                                                           action: choice, launch: launch)
                        try? recovery.confirm(prompt)
                    }
                }
                if replyTaskPrompts[child] == .admitted { continue }
                let status: ReplyTaskPrompt = prompt == nil ? .missing : .admitted
                if replyTaskPrompts[child] != status { replyTaskPrompts[child] = status }
            } catch {
                guard !Task.isCancelled, epoch == connectionEpoch else { return }
                if replyTaskPrompts[child] == .missing { replyTaskPrompts[child] = nil }
            }
        }
    }

    /// Puts an emoji on one text of a reply, or takes it back when it is already there.
    func react(_ emoji: String, to target: OCReactionTarget, text: String) async {
        // An archived chat rests. A thumb on its last question would start it again.
        guard !deactivated, session.archivedAt == nil else { return }
        let sending = choosing.keys.contains(target)
        choosing.updateValue(reactions[target] == emoji ? nil : emoji, forKey: target)
        // A slow server still has the last one. This one follows as soon as it answers.
        guard !sending else { return }
        defer { choosing.removeValue(forKey: target) }
        var chosen: String?, answered = false
        repeat {
            // The connection often drops for a second or two. The emoji shows meanwhile, and goes out once it's back.
            let deadline = ContinuousClock.now + reactionPatience
            while !connected, !deactivated, !Task.isCancelled, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            guard !deactivated, session.archivedAt == nil else { return }
            guard connected else {
                reactionFailed("Your reaction wasn’t saved. Try it again.")
                return
            }
            dismissReactionProblem()
            chosen = choosing[target] ?? nil
            // A question gets one answer. A second thumb only changes the emoji.
            if await saveReaction(chosen, to: target, text: text, mayAnswer: !answered) { answered = true }
        } while !deactivated && choosing[target] != .some(chosen)
    }

    /// The owner has seen it, or a new emoji takes its place.
    func dismissReactionProblem() {
        guard let reactionProblem else { return }
        if error == reactionProblem { error = nil }
        self.reactionProblem = nil
    }

    private func reactionFailed(_ problem: String) {
        reactionProblem = problem
        error = problem
    }

    /// Returns whether it answered a question.
    private func saveReaction(_ chosen: String?, to target: OCReactionTarget, text: String, mayAnswer: Bool) async -> Bool {
        func known() -> String? { OCReactions(rows: rows, waiting: unreadReactions)[target] }
        let previous = known()
        var answer = false
        let unread = OCReactions.unread(target, in: unreadReactions)
        if let chosen { OCRecentReactions.update(in: .ocProfile(profile)) { $0.use(chosen, at: .now) } }
        var sent: OCValue?
        let saved: Bool?
        do {
            // An answer can wake the model and deliver the old reaction if it is still waiting.
            for item in unread {
                try await client.withdraw(id, inboxID: item)
                unreadReactions.removeAll { $0["id"].string == item }
            }
            if !unread.isEmpty { await synchronize() }
            // The owner can have tapped again meanwhile, and a thumb that was taken back must not answer.
            guard !deactivated, session.archivedAt == nil, choosing[target] == .some(chosen) else { return false }
            answer = mayAnswer && chosen.map { !working && !waitingForUser && OCReactions.answers($0, to: target, in: rows) } ?? false
            let current = known()
            if let shown = chosen ?? current, chosen != current {
                let item = OCSessionClient.newMessageID()
                sent = ["id": .string(item), "type": "synthetic",
                        "payload": ["metadata": OCReactions.metadata(shown, removed: chosen == nil, on: target)]]
                saved = try? await client.react(id, id: item, emoji: shown, removed: chosen == nil, to: target, text: text, answer: answer)
            } else {
                saved = true
            }
        } catch { saved = false }
        await synchronize()
        answer = answer && sent != nil && saved != false
        guard !deactivated else { return answer }
        if saved == true {
            // A slow server can have it without showing it yet. The next good read replaces this copy.
            if let sent, snapshotTimedOut || !connected, known() != chosen { unreadReactions.append(sent) }
            return answer
        }
        guard !connected || known() != chosen else { return answer }
        guard chosen != nil, let previous, !unread.isEmpty, known() != previous else {
            // A lost connection says so first.
            let lost = error
            reactionFailed("Your reaction wasn’t saved. Try it again.")
            if let lost { error = lost }
            return answer
        }
        guard connected, saved == false else {
            reactionFailed("Your old reaction was removed. Couldn’t confirm your new reaction.")
            return answer
        }
        let restored = try? await client.react(id, emoji: previous, removed: false, to: target, text: text, answer: false)
        await synchronize()
        guard !deactivated else { return false }
        if restored == true || known() == previous {
            reactionFailed("Your new reaction wasn’t saved. Your old reaction was restored.")
        } else if restored == false {
            reactionFailed("Your new reaction wasn’t saved. Your old reaction is gone.")
        } else {
            reactionFailed("Your new reaction wasn’t saved. Couldn’t confirm your old reaction was restored.")
        }
        return false
    }

    nonisolated static func taskOfferDefaultsKey(profile: String, sessionID: String) -> String {
        "unbound.resolvedTaskOffers." + OCDraftFile.path(profile: profile, id: sessionID).lastPathComponent
    }

    func resolveTaskReplyOffer(_ messageID: String, admittedChild: String? = nil) {
        if let admittedChild, replyTaskPrompts[admittedChild] != .admitted {
            replyTaskPrompts[admittedChild] = .admitted
        }
        guard resolvedTaskOffers.insert(messageID).inserted else { return }
        UserDefaults.ocProfile(profile).set(resolvedTaskOffers.sorted(), forKey: resolvedTaskOffersKey)
    }

    func sendReplyFollowUp(_ action: OCReplyFollowUp, messageID: String) async {
        guard action.kind == .chat,
              replyFollowUpsByMessage()[messageID]?.contains(action) == true else { return }
        let item = OCOutgoing(id: action.deliveryID(in: id, replyingTo: messageID), text: action.label,
                              files: [], offers: outgoingStyle)
        // A pill submits its visible request separately from any composer draft.
        var saved = composer
        saved.pending = item
        guard commitDraft(saved) else { return }
        lastReplyFollowUpMessageID = messageID
        await startTransmit(item)?.value
    }

    /// Tells the agent that a missing Mac permission is on now.
    func sendAccessReady(_ need: OCAccessNeed) async {
        guard !deactivated, !hasPendingDelivery, !working, connected,
              OCAccessNeed.latest(in: rows) == need else { return }
        let item = OCOutgoing(id: need.deliveryID(in: id), text: need.reply, files: [], offers: outgoingStyle)
        var saved = composer
        saved.pending = item
        guard commitDraft(saved) else { return }
        await startTransmit(item)?.value
    }

    private var canAskAgain: Bool {
        !deactivated && !draftReadFailed && loaded && connected && !working && !waitingForUser && !hasPendingDelivery
    }

    enum ArtifactIdeaAction: Equatable, Sendable { case send, addToDraft }

    var artifactIdeaAction: ArtifactIdeaAction { canAskAgain ? .send : .addToDraft }

    var artifactIdeaDraftIssue: String? {
        if draftReadFailed { return String(localized: "Open Chat to retry the saved draft.") }
        return composer.text.hasPrefix("/") ? String(localized: "Send or clear the command in Chat first.") : nil
    }

    func submitArtifactIdea(_ action: ArtifactIdeaAction) -> Bool {
        let idea = artifactDraft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !deactivated, !idea.isEmpty else { return false }
        let send = action == .send && canAskAgain
        guard send || artifactIdeaDraftIssue == nil else { return false }
        let request = artifactDraft.format.request(idea)
        let item = send ? OCOutgoing(id: OCSessionClient.newMessageID(), text: request,
                                     files: [], offers: outgoingStyle) : nil
        var draft = composer
        if let item { draft.pending = item } else { draft.appendIdea(request) }
        // Write both changes together so reopening can't restore an accepted idea in Make.
        draft.artifactDraft = nil
        guard commitDraft(draft, item == nil ? .editComposer : .keepComposer) else { return false }
        artifactDraftNotice = item == nil ? String(localized: "Idea saved to draft. Send it when ready.") : nil
        if let item { startTransmit(item) }
        return true
    }

    func clearArtifactDraftNotice() { artifactDraftNotice = nil }

    /// A picture retry sends a separate request so the message box keeps its draft.
    func askAgain(_ request: String) async {
        guard canAskAgain else { return }
        let item = OCOutgoing(id: OCSessionClient.newMessageID(), text: request, files: [], offers: outgoingStyle)
        var saved = composer
        saved.pending = item
        guard commitDraft(saved) else { return }
        await startTransmit(item)?.value
    }

    var canAskForCatchUp: Bool {
        !deactivated && !draftReadFailed && loaded && connected && !hasPendingDelivery && !waitingForUser
    }

    /// Asks in the chat, so the answer is an ordinary reply. The draft in the composer stays.
    func askForCatchUp() async {
        guard canAskForCatchUp else { return }
        let item = OCOutgoing(id: OCSessionClient.newMessageID(),
                              text: String(localized: "Catch me up. What changed, what needs me, and what’s next?"),
                              files: [], offers: outgoingStyle)
        var saved = composer
        saved.pending = item
        guard commitDraft(saved) else { return }
        await startTransmit(item)?.value
    }

    var canStopTrying: Bool {
        guard !deactivated, !confirmingStoppedDelivery, let item = pendingDelivery, !item.isCommand, item.delivery != .queue else { return false }
        guard item.stopped != true else { return false }
        return waitingToResumeDelivery || sendingID == item.id
    }

    func stopTrying(messageID: String? = nil) async {
        guard canStopTrying, messageID == nil || composer.pending?.id == messageID else { return }
        confirmingStoppedDelivery = true
        defer { confirmingStoppedDelivery = false }
        // Cancelling the request can lose its receipt. Keep its ID for later reads and retries.
        var stopped = composer
        stopped.pending?.stopped = true
        guard commitDraft(stopped) else { return }
        deliveryError = Self.stopped
        cancelRetry()
        sendTask?.cancel()
        await synchronize()
    }

    func retry(messageID: String? = nil) async {
        guard canReviewDelivery, var item = composer.pending, messageID == nil || item.id == messageID,
              !item.isCommand, item.delivery != .queue, !retrying else { return }
        retrying = true
        defer { retrying = false }
        cancelRetry()
        await synchronize()
        guard !Task.isCancelled, canReviewDelivery, composer.pending == item else { return }
        if item.stopped == true || item.retryBlocked == true {
            item.stopped = nil
            item.retryBlocked = nil
            var saved = composer
            saved.pending = item
            guard commitDraft(saved) else { return }
        }
        await startTransmit(item)?.value
    }

    /// A missing receipt can mean OpenCode already has the prompt. Don't offer to edit it while checking.
    var awaitingReceipt: Bool {
        guard let pending = pendingDelivery else { return false }
        return sendingID == pending.id ||
            (session.archivedAt == nil && !requiresManualSend && (deliveryError == nil || deliveryError == Self.reconnecting))
    }

    var requiresManualSend: Bool {
        guard let item = pendingDelivery else { return false }
        return item.automaticallyRetries && !item.isRecentlySubmitted
    }

    var deliveryStatusReason: String? {
        if session.archivedAt != nil, !sending, pendingDelivery?.automaticallyRetries == true {
            return String(localized: "This conversation is archived. Restore it to send this message.")
        }
        if requiresManualSend, !sending {
            return String(localized: "This saved message won’t send automatically. Send it if you still want to.")
        }
        return deliveryError
    }

    var showsDeliveryRetry: Bool { session.archivedAt == nil && !requiresManualSend && deliveryRetrying && deliveryRetryIsSlow }

    private var canReviewDelivery: Bool {
        !deactivated && session.archivedAt == nil && !sending && !confirmingStoppedDelivery && awaitsDelivery
    }
    var canRestoreUnsent: Bool {
        guard canReviewDelivery, let item = pendingDelivery else { return false }
        // While retrying, a message whose POST never started is already safe to return to the draft.
        let retryWithoutPost = deliveryError == Self.reconnecting && item.postMayHaveStarted != true
        guard !awaitingReceipt || retryWithoutPost else { return false }
        return item.delivery != .queue || item.holdRejected == true
    }
    var canEditUnsent: Bool {
        canRestoreUnsent && pendingDelivery?.postMayHaveStarted != true
    }

    func restoreUnsent(messageID: String? = nil) {
        guard canEditUnsent, let item = composer.pending, messageID == nil || item.id == messageID else { return }
        guard composer.text.isEmpty, composer.files.isEmpty, composer.pastes == nil, composer.editing == nil,
              composer.visitorFeedback == nil, composer.replyTo == nil else {
            error = "Clear the current draft before editing this pending message. Both drafts are saved."
            return
        }
        // The edited message still has the first place. Followers stay saved until it is submitted.
        var restored = composer
        restored.restore(item)
        guard commitDraft(restored, .replaceComposer) else { return }
        cancelRetry()
        deliveryError = nil
        onDeliverySettled?(id)
    }

    /// An edited message holds back the ones after it. If it is given up, they can still go.
    var canSendWaiting: Bool { !deactivated && !sending && pendingDelivery == nil && !waitingDeliveries.isEmpty }

    func sendWaiting() {
        guard canSendWaiting else { return }
        var next = composer
        next.advanceDelivery()
        guard let item = next.pending, commitDraft(next) else { return }
        startTransmit(item)
    }

    /// A native echo settles delivery even if the POST or an unrelated question read is still waiting.
    private func confirmPublishedPrompt(in queuedInputs: [OCValue], history: [OCMessage]) -> Task<Void, Never>? {
        guard let item = composer.pending, !item.isCommand else { return nil }
        guard seesAdmission(item, in: queuedInputs, history: history) else { return nil }
        return acknowledgeConfirmedPrompt(item)
    }

    private func confirmsInbox(_ row: OCValue, _ item: OCOutgoing) -> Bool {
        row["id"].string == item.id && row["sessionID"].string == id
            && row["type"].string == "user" && row["payload"]["text"].string == item.sentText
            && confirmsVisitorCard(row, item)
    }

    private func confirmPendingByID(epoch: UInt64) async {
        guard let item = composer.pending, !item.isCommand else { return }
        // A confirmed message may already be older than the visible tail.
        if let row = try? await client.message(id, messageID: item.id),
           !Task.isCancelled, epoch == connectionEpoch, composer.pending?.id == item.id, confirms(row, item) {
            await acknowledgeConfirmedPrompt(item)?.value
        }
    }

    private func seesAdmission(_ item: OCOutgoing, in queuedInputs: [OCValue], history: [OCMessage]) -> Bool {
        queuedInputs.contains { confirmsInbox($0, item) } || history.contains { confirms($0, item) }
    }

    private func confirmUnconfirmedHolds(in queuedInputs: [OCValue], history: [OCMessage]) {
        guard let unclear = composer.unconfirmedHolds else { return }
        let confirmed = unclear.filter { seesAdmission($0, in: queuedInputs, history: history) }
        retireUnconfirmedHolds(Set(confirmed.map(\.id)))
    }

    private func retireUnconfirmedHolds(_ ids: Set<String>) {
        guard let unresolved = composer.unconfirmedHolds else { return }
        let kept = unresolved.filter { !ids.contains($0.id) }
        guard kept != unresolved else { return }
        var next = composer
        next.unconfirmedHolds = kept.isEmpty ? nil : kept
        guard commitDraft(next) else { return }
        if kept.isEmpty, deliveryError == Self.unconfirmedHold, composer.pending == nil { deliveryError = nil }
    }

    /// Read the native ID even if delivered beyond the current page. Absence
    /// is not proof the ambiguous POST failed, so it never enables resend.
    func checkUnconfirmedHold(_ messageID: String) async {
        await synchronize()
        await checkUnconfirmedHolds(messageID: messageID)
    }

    private func checkUnconfirmedHolds(messageID: String? = nil) async {
        let epoch = connectionEpoch
        for item in composer.unconfirmedHolds ?? [] where messageID == nil || item.id == messageID {
            guard !deactivated, connected, !Task.isCancelled, epoch == connectionEpoch else { return }
            if let row = try? await client.message(id, messageID: item.id),
               !deactivated, !Task.isCancelled, epoch == connectionEpoch, confirms(row, item) {
                retireUnconfirmedHolds([item.id])
            }
        }
    }

    struct HeldRecovery: Sendable {
        let text: String
        let files: [OCComposeFile]
    }

    /// An explicit, read-only copy for recovery. It cannot become a pending
    /// submission and never replaces the current composer.
    func recoverUnconfirmedHold(_ messageID: String) -> HeldRecovery? {
        guard !deactivated, !Task.isCancelled,
              let item = composer.unconfirmedHolds?.first(where: { $0.id == messageID }) else { return nil }
        return HeldRecovery(text: item.sentText, files: item.files)
    }

    private func confirms(_ row: OCMessage, _ item: OCOutgoing) -> Bool {
        // Only use fresh session-scoped history. Older payloads can omit sessionID,
        // but an explicit value must agree with the session in the request.
        (row.raw.object["sessionID"].map { $0.string == id } ?? true) &&
            row.id == item.id && row.type == "user" && row.text == item.sentText && confirmsVisitorCard(row.raw, item)
    }

    private func confirmsVisitorCard(_ row: OCValue, _ item: OCOutgoing) -> Bool {
        guard let batch = item.visitorFeedback else { return true }
        return OCVisitorFeedbackBatch.read(row, text: item.sentText) == batch
    }

    private func acknowledgeConfirmedPrompt(_ item: OCOutgoing) -> Task<Void, Never>? {
        acknowledge(item)
        guard item.questionIDs?.isEmpty == false else { return nil }
        return retryQuestionClosures()
    }

    private func acknowledge(_ item: OCOutgoing) {
        guard !deactivated, composer.pending?.id == item.id else { return }
        var next = composer
        next.advanceDelivery()
        // Persist the dependency in the same write that retires the delivered draft.
        // Once admitted, only the forms need retrying, not the message itself.
        if let captured = item.questionIDs { Self.addQuestionsToClose(captured, to: &next) }
        guard commitDraft(next) else { return }
        for row in rows.reversed() {
            guard let offer = OCReplyFollowUps.offer(in: row, requiringTask: true),
                  offer.actions.contains(where: {
                      $0.kind == .chat && $0.label == item.sentText && $0.deliveryID(in: id, replyingTo: row.id) == item.id
                  }) else { continue }
            resolveTaskReplyOffer(row.id)
            break
        }
        deliveryError = nil
        cancelRetry()
        if !sending { continueDelivery(after: item) }
    }

    private func continueDelivery(after item: OCOutgoing) {
        if let next = composer.pending {
            if next.id != item.id { startTransmit(next, automatically: true) }
        } else {
            onDeliverySettled?(id)
        }
    }

    /// A call can prove native admission through a receipt or a later read. Use the
    /// same durable cleanup as typed prompts; this never sends the prompt again.
    func closeQuestionsAfterPromptAdmission(_ questions: [String]) async {
        guard !deactivated else { return }
        var next = composer
        Self.addQuestionsToClose(questions, to: &next)
        if commitDraft(next) {
            await retryQuestionClosures()?.value
        } else {
            // A local draft-write failure must not leave a confirmed native prompt blocked.
            _ = await client.leaveOpen(questions, in: id)
        }
    }

    private static func addQuestionsToClose(_ captured: [String], to draft: inout OCDraftFile) {
        guard !captured.isEmpty else { return }
        var waiting = draft.admittedQuestionIDs ?? []
        for question in captured where !waiting.contains(question) { waiting.append(question) }
        draft.admittedQuestionIDs = waiting
    }

    @discardableResult
    private func retryQuestionClosures(scheduleRetry: Bool = true) -> Task<Void, Never>? {
        if let questionClosure { return questionClosure }
        guard !deactivated, let questions = composer.admittedQuestionIDs, !questions.isEmpty else { return nil }
        let task = Task { [weak self, client, id] in
            let settled = await client.leaveOpen(questions, in: id)
            guard let self else { return }
            defer {
                questionClosure = nil
                if scheduleRetry { retryQuestionClosuresAfterFailure() }
            }
            guard !deactivated, !settled.isEmpty else { return }
            var next = composer
            let remaining = next.admittedQuestionIDs?.filter { !settled.contains($0) } ?? []
            next.admittedQuestionIDs = remaining.isEmpty ? nil : remaining
            guard commitDraft(next) else { return }
            if remaining.isEmpty { onDeliverySettled?(id) }
        }
        questionClosure = task
        return task
    }

    private func retryQuestionClosuresAfterFailure() {
        guard !deactivated, awaitsQuestionClosure, questionClosureRetry == nil else { return }
        questionClosureRetry = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.questionClosureRetry = nil }
            }
            // A failed close may be the only thing that failed. In that case
            // neither a question event nor a connection event will retry it.
            for delay in [1, 2, 4] {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                guard let self, connected, awaitsQuestionClosure, !Task.isCancelled else { return }
                await retryQuestionClosures(scheduleRetry: false)?.value
            }
        }
    }

    /// A promoted item may no longer be allowed to send. Do not drop it.
    private func pauseBeforeSending(_ item: OCOutgoing) {
        if item.automaticallyRetries {
            deliveryError = Self.savedWaiting
        } else if item.isCommand {
            deliveryError = "The command wasn’t sent. Edit it to return it to your draft."
        } else if item.delivery == .queue {
            if item.postMayHaveStarted {
                deliveryError = Self.unconfirmedHold
            } else {
                // This Hold never started; keep it editable, not an uncertain receipt.
                var draft = composer
                draft.pending?.holdRejected = true
                commitDraft(draft)
                deliveryError = "The message wasn’t held. Edit it to return it to your draft."
            }
        }
    }

    @discardableResult
    private func startTransmit(_ item: OCOutgoing, automatically: Bool = false) -> Task<Void, Never>? {
        guard !deactivated, !draftReadFailed, !sending, sendTask == nil, item.id == composer.pending?.id else { return nil }
        guard session.archivedAt == nil, !automatically || item.isRecentlySubmitted else {
            pauseBeforeSending(item)
            return nil
        }
        // Displaying an accepted checkpoint isn't proof that the pending prompt is on disk.
        guard !draftReopenedBeforeSave || saveDraft() else { return nil }
        // Changing the visible thread must leave the send running.
        sendingID = item.id
        let modelSave = modelChanges.inFlight
        let task = Task {
            await self.transmit(item, automatically: automatically, after: modelSave)
            self.sendingID = nil
            self.sendTask = nil
            self.continueDelivery(after: item)
        }
        sendTask = task
        return task
    }

    private struct AutomaticDeliveryExpired: Error {}

    private func transmit(_ item: OCOutgoing, automatically: Bool, after modelSave: Task<Bool, Never>?) async {
        guard !deactivated, !Task.isCancelled else { return }
        // Keep the retry explanation on screen while an automatic attempt is in flight.
        if deliveryError != Self.reconnecting || !deliveryRetrying { deliveryError = nil }
        let hadMarker = composer.pending?.id == item.id && composer.pending?.postMayHaveStarted == true
        var attemptedPrompt = false
        do {
            if item.selectedSkillHasDraft == true {
                throw OCError(Self.skillWithDraftError)
            }
            if let receipt = try await post(item, automatically: automatically, after: modelSave, attemptedPrompt: &attemptedPrompt) {
                guard !deactivated, !Task.isCancelled, composer.pending?.id == item.id else { return }
                if let prompt = OCQueuedPrompt(raw: receipt, scopeID: client.api.scopeID) {
                    releaseBackgroundText(inbox: [prompt.raw])
                    accepted.append(prompt)
                }
            }
            guard !deactivated, !Task.isCancelled else { return }
            await acknowledgeConfirmedPrompt(item)?.value
            await synchronize()
        } catch is AutomaticDeliveryExpired {
            if !deactivated, item.id == composer.pending?.id { pauseBeforeSending(item) }
        } catch {
            guard !deactivated, !Task.isCancelled, item.id == composer.pending?.id else { return }
            #if os(macOS)
            if macLasso?.prompt == item.id { macLasso?.stop() }
            #endif
            let status = (error as? OCError)?.status ?? 0
            let refused = (error as? OCError)?.promptRejected == true
            let promptRefusal = (error as? OCError)?.promptRefusal == true
            let providerRefusal = (error as? OCError)?.providerRefusal == true
            let notSent = error.provesRequestWasNotSent
            let modelFailure = Self.isModelNotSaved(error)
            let started = composer.pending?.postMayHaveStarted == true
            let uncertain = !promptRefusal && !providerRefusal && !modelFailure &&
                (error is URLError || status >= 500 || status == 429 || status == 408 ||
                 (started && status == 0))
            // A refusal or offline failure settles only this attempt, and only when no earlier
            // attempt for this message may already have been admitted.
            let settledWithoutAdmission = !hadMarker && attemptedPrompt && !item.isCommand && !modelFailure &&
                (promptRefusal || notSent)
            if item.delivery == .queue {
                // Even a broken or lost receipt can follow admission. Never let Edit create a
                // new submission unless the request never went out or stock explicitly refused it.
                if !hadMarker && (!attemptedPrompt || refused || (attemptedPrompt && notSent)) {
                    var draft = composer
                    draft.pending?.holdRejected = true
                    draft.pending?.postStarted = nil
                    draft.pending?.modelCheckedPostStarted = nil
                    draft.pending?.visitorPostStarted = nil
                    commitDraft(draft)
                    deliveryError = status == 409
                        ? "This conversation is read-only. Edit to return the message to your draft."
                        : OCServerSelection.explain(error)
                } else {
                    var next = composer
                    next.keepUnconfirmedHold(item)
                    next.advanceDelivery()
                    commitDraft(next)
                    deliveryError = Self.unconfirmedHold
                }
            } else if uncertain && !item.isCommand {
                if settledWithoutAdmission { clearPostMarkers() }
                deliveryError = item.stopped == true ? Self.stopped : Self.reconnecting
                scheduleRetry()
            } else {
                cancelRetry()
                if !item.isCommand {
                    // A terminal failure stays manual after relaunch. A provider
                    // refusal may follow admission, so keep any uncertain marker.
                    var rejected = composer
                    rejected.pending?.retryBlocked = true
                    if settledWithoutAdmission {
                        rejected.pending?.postStarted = nil
                        rejected.pending?.modelCheckedPostStarted = nil
                        rejected.pending?.visitorPostStarted = nil
                    }
                    commitDraft(rejected)
                }
                deliveryError = uncertain
                    ? "Command delivery is uncertain. Check the conversation before sending it again."
                    : OCServerSelection.explain(error)
            }
        }
    }

    private func clearPostMarkers() {
        var draft = composer
        draft.pending?.postStarted = nil
        draft.pending?.modelCheckedPostStarted = nil
        draft.pending?.visitorPostStarted = nil
        commitDraft(draft)
    }

    private func post(_ item: OCOutgoing, automatically: Bool, after modelSave: Task<Bool, Never>?,
                      attemptedPrompt: inout Bool) async throws -> OCValue? {
        var closeAdmission: AsyncStream<Void>.Continuation?
        defer {
            if let closeAdmission {
                modelAdmission = nil
                closeAdmission.finish()
            }
        }
        if let required = item.requiredModel {
            if let modelSave, !(await modelSave.value) { throw Self.modelNotSaved }
            try Task.checkCancellation()
            guard modelChanges.desired == nil else { throw Self.modelNotSaved }
            // Keep another local selection behind the read and the prompt, not behind its reply or UI refresh.
            let admission = AsyncStream<Void>.makeStream()
            modelAdmission = admission.stream
            closeAdmission = admission.continuation
            let current = try await client.session(id)
            guard let required = OCModelReference(native: required),
                  current.directory == session.directory, current.workspaceID == session.workspaceID,
                  current.archivedAt == nil, OCModelReference(native: current.model) == required else { throw Self.modelNotSaved }
            try Task.checkCancellation()
        }
        if let correction = item.correction, messageDeletions.removedIDs.contains(correction.messageID) {
            throw Self.unavailableQuote
        }
        let files = try (item.kept ?? []).map { OCPromptFile(uri: $0.uri, name: $0.name) } + item.files.flatMap { try $0.inputs() }
        // A message sent during a reply always joins that reply.
        let delivery = item.delivery ?? .steer
        if item.isCommand {
            guard !automatically || item.isRecentlySubmitted else { throw AutomaticDeliveryExpired() }
            try await runCommand(item.text, files: files, agents: item.mentionedAgents ?? [], delivery: delivery)
            return nil
        }
        if let review = item.visitorFeedback {
            // The current marker survives a lost reply, even on a retry with an older snapshot.
            guard let pending = composer.pending, pending.id == item.id else { throw CancellationError() }
            try await verifyVisitorPrompt(review, attempted: pending.postMayHaveStarted)
            try Task.checkCancellation()
            guard !deactivated, composer.pending?.id == item.id else { throw CancellationError() }
        }
        // Model or visitor checks can outlast the automatic send window.
        guard !automatically || item.isRecentlySubmitted else { throw AutomaticDeliveryExpired() }
        if composer.pending?.postStarted != true {
            guard composer.pending?.id == item.id else { throw CancellationError() }
            var draft = composer
            draft.pending?.postStarted = true
            guard commitDraft(draft) else { throw OCError("Couldn’t save the outgoing message.") }
        }
        attemptedPrompt = true
        return try await client.send(id, messageID: item.id, text: item.sentText, files: files,
                                     agents: item.mentionedAgents ?? [], delivery: delivery,
                                     resume: delivery == .queue ? false : nil,
                                     offers: item.offers ?? .off, replyTo: item.replyTo, pastes: item.pastes ?? [],
                                     correction: item.correction, held: delivery == .queue, visitorFeedback: item.visitorFeedback)
    }

    /// Recheck before both a first post and a retry. A refusal never changes the native message ID
    /// or makes an already attempted message editable; only an admission receipt can settle that attempt.
    private func verifyVisitorPrompt(_ review: OCVisitorFeedbackBatch, attempted: Bool) async throws {
        let epoch = connectionEpoch
        let unverified = OCError(attempted
            ? "OpenCode couldn’t confirm the visitor comments again. Check this chat for the earlier send."
            : "OpenCode couldn’t verify the visitor comments for this chat. Your draft wasn’t sent.")
        do {
            guard let feedback = try await OCVisitorCommentsAPI.forArtifact(review.artifactID, library: .init(api: client.api)) else {
                throw unverified
            }
            let target = try await review.destination { quote in
                guard !deactivated, epoch == connectionEpoch else { throw CancellationError() }
                // The saved card records verified attribution only for the named-link namespace.
                let source = feedback.scoped(to: quote.emailVerified ? .namedLinks : .publicLinks)
                try await source.requireCurrentQuote(quote)
                return try await source.resolveDestination(for: quote.comment)
            }
            guard !deactivated, epoch == connectionEpoch else { throw CancellationError() }
            guard target == id else { throw unverified }
        } catch is CancellationError {
            throw CancellationError()
        } catch let issue as OCVisitorCommentsAPI.QuoteIssue {
            if attempted { throw unverified }
            throw OCError(issue.localizedDescription)
        } catch {
            throw unverified
        }
    }

    private static let modelNotSaved = OCError("Couldn’t confirm the selected model or effort. Your message wasn’t sent.")

    private static func isModelNotSaved(_ error: Error) -> Bool {
        guard let error = error as? OCError else { return false }
        return error.status == nil && error.errorDescription == modelNotSaved.errorDescription
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        retryID = nil
        retryGraceTask?.cancel()
        retryGraceTask = nil
        deliveryRetrying = false
        deliveryRetryIsSlow = false
    }

    private func scheduleRetry() {
        guard !deactivated, session.archivedAt == nil, retryTask == nil, let item = composer.pending, item.resumesOnConnection,
              deliveryError == nil || deliveryError == Self.reconnecting else { return }
        let retry = UUID()
        retryID = retry
        deliveryRetrying = true
        let grace = deliveryGrace
        let delays = retryDelays
        retryGraceTask?.cancel()
        if !deliveryRetryIsSlow {
            retryGraceTask = Task { [weak self] in
                guard (try? await Task.sleep(for: grace)) != nil else { return }
                guard let self, !Task.isCancelled, self.retryID == retry, self.deliveryRetrying else { return }
                self.deliveryRetryIsSlow = true
            }
        } else {
            retryGraceTask = nil
        }
        retryTask = Task { [weak self] in
            defer {
                if self?.retryID == retry {
                    self?.retryTask = nil
                    self?.retryID = nil
                    self?.retryGraceTask?.cancel()
                    self?.retryGraceTask = nil
                    self?.deliveryRetrying = false
                    self?.deliveryRetryIsSlow = false
                }
            }
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.canAutomaticallyRetry(item) else { return }
                // Reconnecting can start this loop, but its shorter limit ends there.
                await OCAPI.$readTimeout.withValue(nil) { await self.synchronize() }
                guard !Task.isCancelled, self.canAutomaticallyRetry(item) else { return }
                if self.sending { continue }
                await self.startTransmit(item, automatically: true)?.value
                if self.deliveryError != Self.reconnecting { return }
            }
            if self?.composer.pending?.id == item.id {
                self?.deliveryError = Self.stillOffline
            }
        }
    }

    /// A working connection restarts the oldest message that is still waiting, exactly as it was saved.
    /// Messages after it follow through the normal receipt path; a message the owner stopped stays stopped.
    private func resumeWaitingDelivery(epoch: UInt64) {
        guard !deactivated, !retrying, !confirmingStoppedDelivery, !sending, sendTask == nil,
              let item = composer.pending, waitsForConnection else { return }
        if let wake = deliverySnapshotWake, wake.epoch == epoch, wake.messageID == item.id { return }
        guard startTransmit(item, automatically: true) != nil else { return }
        deliverySnapshotWake = (epoch, item.id)
        if deliveryError == Self.stillOffline || deliveryError == Self.savedWaiting {
            // The card is already visible. Keep its controls while this receipt is pending.
            deliveryError = Self.reconnecting
            deliveryRetrying = true
            deliveryRetryIsSlow = true
        }
    }

    var waitsForConnection: Bool { session.archivedAt == nil && waitingToResumeDelivery }

    private var waitingToResumeDelivery: Bool {
        guard pendingDelivery?.resumesOnConnection == true else { return false }
        return deliveryError == Self.stillOffline || deliveryError == Self.reconnecting || deliveryError == Self.savedWaiting
    }

    private func canAutomaticallyRetry(_ item: OCOutgoing) -> Bool {
        !deactivated && session.archivedAt == nil && !retrying && composer.pending?.id == item.id &&
            composer.pending?.resumesOnConnection == true &&
            (deliveryError == nil || deliveryError == Self.reconnecting)
    }

    private func runCommand(_ text: String, files: [OCPromptFile], agents: [String], delivery: OCDelivery?) async throws {
        let words = text.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let name = words.first.map(String.init) else { throw OCError("Choose a command.") }
        let args = words.count > 1 ? String(words[1]).trimmingCharacters(in:.whitespacesAndNewlines) : ""
        let base = "/api/session/" + OCAPI.segment(id)
        switch OCOutgoing.StandaloneCommand(rawValue: name) {
        case .compact:
            guard args.isEmpty, files.isEmpty, agents.isEmpty else { throw OCError("Send /compact by itself.") }
            try await client.api.send("POST", base + "/compact", body: [:])
        case .stop:
            guard args.isEmpty, files.isEmpty, agents.isEmpty else { throw OCError("Send /stop by itself.") }
            try await stopReply()
        case .skills:
            guard !args.isEmpty, files.isEmpty, agents.isEmpty else {
                throw OCError("Choose one skill and send it without attachments.")
            }
            if args.contains(where: \.isWhitespace) {
                // Native skill IDs can contain spaces, so resolve the exact ID in this project.
                let query = directory.isEmpty ? [:] : OCAPI.location(directory)
                let inventory: OCValue
                do {
                    inventory = try await client.api.get("/api/skill", query: query)
                } catch {
                    throw OCError("Couldn’t verify this skill. " + OCServerSelection.explain(error))
                }
                guard inventory["data"].array.contains(where: { $0["id"].string == args }) else {
                    throw OCError("Choose one skill without adding a message to the command.")
                }
                try Task.checkCancellation()
            }
            try await client.api.send("POST", "/api/experimental/session/" + OCAPI.segment(id) + "/skill",
                                      body: ["id":.string(args)])
        case nil:
            try await client.command(id, name: name, arguments: args, files: files, agents: agents, delivery: delivery)
        }
    }

    /// A native wake drains the queue after its current reply, including holds.
    var goesOnAfterStop: Bool {
        guard !mayBeAdmittingHold else { return false }
        let visible = visibleInbox
        return !visible.contains(where: \.isHeld) && visible.contains(where: \.isOwners)
    }

    func stop() async {
        do { try await stopReply() }
        catch { self.error = OCServerSelection.explain(error) }
    }

    func stopReply() async throws {
        guard !deactivated, !Task.isCancelled else { return }
        let mayResume = goesOnAfterStop && visibleInbox.contains { $0.isOwners && !$0.isQueued }
        guard stopping.insert(mayResume).inserted else { return }
        defer { stopping.remove(mayResume) }
        var resumes = false
        if mayResume {
            // A different client could have parked a Hold after our last read.
            // If the inbox cannot be read promptly, still stop without waking it.
            let current = try? await OCAPI.$readTimeout.withValue(2) { try await client.inbox(id) }
            resumes = goesOnAfterStop && current.map { inputs in
                !inputs.contains(where: OCQueuedPrompt.marksHold) && inputs.contains {
                    $0["type"] == "user" && $0["delivery"] != "queue" && OCMessage.sentByOwner($0)
                }
            } == true
        }
        guard !deactivated, !Task.isCancelled else { return }
        let interrupted = try await client.abort(id, resume: resumes ? true : nil)
        await synchronize()
        // Interrupt+resume doesn't wake a queue-only inbox. Promote just its first
        // waiting owner prompt. An accepted interrupt may still appear active
        // during cleanup; OpenCode takes the promoted entry when cleanup settles.
        if !resumes, !deactivated, !Task.isCancelled,
           interrupted || (!working && !waitingForUser),
           let prompt = waitingToAnswer(nil, queuedAfterStop: true) {
            try await releaseWaiting(prompt)
        }
    }

    /// Answers a message that was still waiting when the work was stopped.
    func canAnswerWaiting(_ messageID: String? = nil) -> Bool {
        waitingToAnswer(messageID) != nil
    }

    private func waitingToAnswer(_ messageID: String?, queuedAfterStop: Bool = false) -> OCQueuedPrompt? {
        guard loaded, connected, !snapshotTimedOut, goesOnAfterStop,
              queuedAfterStop || (!working && !waitingForUser && !sending) else { return nil }
        return visibleInbox.first { prompt in
            prompt.isOwners && (!queuedAfterStop || prompt.isQueued) && (messageID == nil || prompt.id == messageID)
                && inbox.contains { $0["id"].string == prompt.id }
        }
    }

    func answerWaiting(_ messageID: String? = nil) async {
        guard !deactivated, !Task.isCancelled, !resumingWaiting else { return }
        resumingWaiting = true
        defer { resumingWaiting = false }
        // The native resume call is also an interrupt. Work may have started since the button appeared.
        await synchronize()
        guard !deactivated, !Task.isCancelled, let prompt = waitingToAnswer(messageID) else { return }
        do {
            try await releaseWaiting(prompt)
        } catch { self.error = OCServerSelection.explain(error) }
    }

    private func releaseWaiting(_ prompt: OCQueuedPrompt) async throws {
        do {
            if prompt.isQueued { try await client.steerQueuedPrompt(prompt, in: id) }
            else { _ = try await client.abort(id, resume: true) }
        } catch let error as OCError where prompt.isQueued && error.status == 409 {
            // It can reach history between the read and PATCH. Never post it again.
            await synchronize()
            if !connected || visibleInbox.contains(where: { $0.id == prompt.id && $0.isQueued }) { throw error }
            return
        }
        await synchronize()
    }
}
