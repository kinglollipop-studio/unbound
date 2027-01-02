import Observation
import SwiftUI

/// The comments on one artifact until they are sent. They stay on this device when the artifact closes.
@MainActor @Observable final class OCArtifactComments {
    private final class Reference {
        weak var value: OCArtifactComments?
        init(_ value: OCArtifactComments) { self.value = value }
    }

    private static var opened: [URL: Reference] = [:]

    /// A preview that reopens during a send shares the draft and its sending state.
    static func open(_ item: OCArtifactItem, profile: String) -> OCArtifactComments {
        let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
        if let kept = OCUnsent.value(file, as: OCArtifactComments.self) { return kept }
        if let comments = opened[file]?.value { return comments }
        opened = opened.filter { $0.value.value != nil }
        let comments = OCArtifactComments(item, profile: profile)
        opened[file] = Reference(comments)
        return comments
    }

    private(set) var notes: [OCArtifactNote] = []
    var picking = false {
        didSet { if !picking, editing == nil, !canAdd, !dictation.recording.needsDraft { part = nil } }
    }
    private(set) var part: OCArtifactPart?
    var text = "" {
        didSet {
            if text != oldValue {
                dictation.recording.edited(text)
                keep()
            }
        }
    }
    let dictation: OCArtifactDraftDictation
    private(set) var editorGeneration = UUID()
    private(set) var editing: UUID?
    private(set) var sending = false
    private(set) var problem: String?
    private(set) var draftReview: OCMockupReview.Target?
    private var draftPublicationUpdated: Int?
    private(set) var pendingReview: OCMockupReview.Target?
    private(set) var pendingApproval: OCMockupReview.Approval?
    private(set) var sendingApproval = false
    private var locations: [String: OCPageMark.Placement] = [:]
    private var visiblePath: String?
    /// A retry must send the same prompt to the same chat if the first request arrived.
    @ObservationIgnored private var submission: Submission? {
        didSet { pendingReview = submission?.review }
    }
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let publication: String?
    private var snapshotFile: URL { file.appendingPathExtension("snapshot") }

    convenience init(_ item: OCArtifactItem, profile: String,
                     dictation: OCArtifactDraftDictation = OCArtifactDraftDictation()) {
        let publication: String?
        if case .published(let id) = item.source { publication = id } else { publication = nil }
        self.init(file: OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID), publication: publication, dictation: dictation)
    }

    private init(file: URL, publication: String?, dictation: OCArtifactDraftDictation) {
        self.dictation = dictation
        self.file = file
        self.publication = publication
        guard let data = try? Data(contentsOf: file) else { return }
        if let kept = try? JSONDecoder().decode(Kept.self, from: data) {
            // An older draft may have a message ID with no record of the chat or prompt it belonged to.
            let kept = kept.mappingNotes { $0.mappingPart { $0.restoredFromDraft } }
            (notes, submission) = (kept.notes, kept.submission)
            pendingReview = kept.submission?.review
            draftReview = kept.review
            draftPublicationUpdated = kept.publicationUpdated
            pendingApproval = kept.approval
            if let draft = kept.draft {
                (part, editing) = (draft.part, notes.contains { $0.id == draft.id } ? draft.id : nil)
                text = draft.text
            }
            if let pending = submission { submission = separatingSnapshot(of: pending) }
        } else if let kept = try? JSONDecoder().decode([OCArtifactNote].self, from: data) {
            // The first version of this file held only the finished comments.
            notes = kept.map { $0.mappingPart { $0.restoredFromDraft } }
        }
    }

    private struct Kept: Codable {
        var notes: [OCArtifactNote]
        /// The comment that is still being written. It has the id of the one it changes.
        var draft: OCArtifactNote?
        var submission: Submission?
        var review: OCMockupReview.Target?
        var publicationUpdated: Int?
        var approval: OCMockupReview.Approval?

        func mappingNotes(_ transform: (OCArtifactNote) throws -> OCArtifactNote) rethrows -> Self {
            let pending = try submission.map { pending in
                let comments = pending.comments
                let mapped = try OCSentComments(title: comments.title, notes: comments.notes.map(transform),
                                                publication: comments.publication)
                return Submission(sessionID: pending.sessionID, messageID: pending.messageID, comments: mapped,
                                  files: pending.files, questions: pending.questions, awaitingQuestions: pending.awaitingQuestions,
                                  review: pending.review)
            }
            return try Self(notes: notes.map(transform), draft: draft.map(transform), submission: pending,
                            review: review, publicationUpdated: publicationUpdated, approval: approval)
        }
    }

    struct Submission: Codable, Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let comments: OCSentComments
        /// An earlier draft format stored the artifact alongside every keystroke.
        var files: [String: String]?
        var questions: [String]?
        /// Only true when we know no POST was made. Older drafts have neither field.
        var awaitingQuestions: Bool?
        var review: OCMockupReview.Target? = nil
    }

    private struct Snapshot: Codable {
        let messageID: String
        let files: [String: String]
    }

    /// Keep the inline format if the separate copy can't be saved.
    private func separatingSnapshot(of pending: Submission) -> Submission {
        guard let files = pending.files, !files.isEmpty else { return pending }
        let snapshot = Snapshot(messageID: pending.messageID, files: files)
        guard (try? Self.writeDraft(snapshot, to: snapshotFile)) != nil else { return pending }
        var compact = pending
        compact.files = nil
        return compact
    }

    private func originalFiles(for pending: Submission) -> [String: String]? {
        if let files = pending.files { return files }
        guard let data = try? Data(contentsOf: snapshotFile),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.messageID == pending.messageID else { return nil }
        return snapshot.files
    }

    var canAdd: Bool { text.contains { !$0.isWhitespace } }
    var hasDraft: Bool { canAdd || !notes.isEmpty || dictation.recording.needsDraft }
    var canCommitComment: Bool {
        (canAdd || dictation.recording.busy) && !dictation.blocksAction
    }

    var dictationDestination: OCDictation.Destination? {
        guard part != nil, pendingReview == nil, !sending else { return nil }
        let generation = editorGeneration
        return dictation.destination(text: Binding { [weak self] in
            guard let self, part != nil, editorGeneration == generation else { return "" }
            return text
        } set: { [weak self] words in
            guard let self, part != nil, editorGeneration == generation else { return }
            text = words
        }, save: { [weak self] in
            guard let self, part != nil, editorGeneration == generation else { return false }
            return (try? store(submission)) != nil
        })
    }

    func retainDictation() { OCUnsent.keep(self, for: file) }

    func releaseDictation() {
        if !dictation.recording.needsDraft, OCUnsent.value(file, as: Self.self) === self {
            OCUnsent.keep(nil as OCArtifactComments?, for: file)
        }
    }

    func saveApproval(_ approval: OCMockupReview.Approval?) throws {
        let previous = pendingApproval
        pendingApproval = approval
        do { try store(submission) }
        catch { pendingApproval = previous; throw error }
    }

    func beginApprovalSend(_ approval: OCMockupReview.Approval) -> Bool {
        guard !sendingApproval, pendingApproval == approval else { return false }
        sendingApproval = true
        return true
    }

    func endApprovalSend() { sendingApproval = false }

    func clearApproval(_ approval: OCMockupReview.Approval) throws {
        guard pendingApproval == approval else { return }
        try saveApproval(nil)
    }

    func cannotSendReview(_ message: String) { problem = message }

    func beginPicking(publicationUpdated: Int?) {
        guard !sending else { return }
        if !hasDraft { draftPublicationUpdated = publicationUpdated }
        picking = true
    }

    func needsVersionConfirmation(_ target: OCMockupReview.Target) -> Bool {
        guard hasDraft else { return false }
        if let draftReview { return draftReview.isDifferentVersion(than: target) }
        return draftPublicationUpdated != target.updated
    }

    /// An explicitly reviewed draft can move to the version the owner is now looking at.
    func beginReview(_ target: OCMockupReview.Target, movingDraft: Bool = false) {
        guard !sending, pendingReview == nil, movingDraft || !needsVersionConfirmation(target) else { return }
        draftReview = target
        draftPublicationUpdated = target.updated
        keep()
        picking = true
    }

    /// Starts a comment on a part, or opens the one it already has.
    func choose(_ next: OCArtifactPart) {
        guard !sending, pendingReview == nil else { return }
        if next.kind != .pageSpot {
            if let part, part.sits(on: next) { return }
            if let index = notes.firstIndex(where: { $0.part.sits(on: next) }) { return open(index) }
        }
        if editing == nil, let part, next.adjusts(part) {
            self.part = next
            return keep()
        }
        // Finish in this box before a new pin can replace it.
        guard dictation.canChangeTarget else { return }
        // What was written belongs to the part it was written about.
        add()
        cancel()
        part = next
    }

    /// The parts of a document as it is now. A comment follows its words when they moved.
    func needsSettlement(_ path: String) -> Bool {
        func canMove(_ part: OCArtifactPart) -> Bool { part.path == path && !part.quote.isEmpty }
        return pendingReview == nil && (part.map(canMove) == true || notes.contains { canMove($0.part) })
    }

    func settle(_ path: String, parts: [OCArtifactPart]) {
        guard needsSettlement(path) else { return }
        func settled(_ part: OCArtifactPart) -> OCArtifactPart {
            guard part.path == path, !part.quote.isEmpty,
                  !parts.contains(where: { $0.anchor == part.anchor && $0.kind == part.kind && $0.quote == part.quote }) else { return part }
            let same = parts.filter { $0.kind == part.kind && $0.quote == part.quote }
            return same.count == 1 ? part.moved(to: same[0].anchor) : part
        }
        let now = notes.map { OCArtifactNote(id: $0.id, part: settled($0.part), text: $0.text) }
        if let part { self.part = settled(part) }
        guard now != notes else { return }
        notes = now
        keep()
    }

    func open(_ index: Int) {
        guard notes.indices.contains(index), notes[index].id != editing, !sending, pendingReview == nil else { return }
        guard dictation.canChangeTarget else { return }
        if canAdd { add() } else { cancel() }
        (editing, part, text) = (notes[index].id, notes[index].part, notes[index].text)
    }

    func add() {
        guard part != nil, pendingReview == nil, !dictation.blocksAction else { return }
        if dictation.recording.busy {
            dictation.commit.afterDictation(.send, using: dictation.recording) { [weak self] in self?.add() }
            return
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let part, !words.isEmpty, pendingReview == nil else { return }
        if let index = notes.firstIndex(where: { $0.id == editing }) { notes[index].text = words }
        else { notes.append(.init(part: part, text: words)) }
        cancel()
        changed()
    }

    func cancel() {
        editorGeneration = UUID()
        dictation.cancel()
        (part, text, editing) = (nil, "", nil)
    }

    func remove() {
        guard pendingReview == nil else { return }
        notes.removeAll { $0.id == editing }
        cancel()
        changed()
    }

    func send(title: String, files: [String: String], review: OCMockupReview.Target? = nil,
              questions: @MainActor (String) async throws -> [String] = { _ in [] },
              chat: @MainActor () async throws -> String,
              _ deliver: @MainActor (Submission) async throws -> Void) async -> Bool {
        guard !notes.isEmpty, part == nil, !sending, pendingApproval == nil else { return false }
        if submission == nil, review.map(needsVersionConfirmation) ?? (draftReview != nil) {
            problem = String(localized: "Review these comments on the current version before sending.")
            return false
        }
        (sending, problem) = (true, nil)
        defer { sending = false }
        do {
            var pending: Submission
            var original: [String: String]?
            if let submission { pending = submission }
            else {
                let sent = OCSentComments(title: title, notes: notes, publication: publication)
                let sessionID = try await chat()
                let first = Submission(sessionID: sessionID, messageID: OCSessionClient.newMessageID(), comments: sent,
                                       files: files, awaitingQuestions: true, review: review)
                pending = separatingSnapshot(of: first)
                original = files
                submission = pending
                keep()
            }
            if pending.awaitingQuestions == true {
                pending.questions = try await questions(pending.sessionID)
                pending.awaitingQuestions = nil
                try store(pending)
                submission = pending
            }
            try Task.checkCancellation()
            try await deliver(pending)
            if let version = original ?? originalFiles(for: pending) { remember(version) }
            notes = []
            draftReview = nil
            draftPublicationUpdated = nil
            picking = false
            changed()
            return true
        } catch {
            // Only a definitive refusal allows the owner to edit or move the original draft.
            if let pending = submission,
               (error as? OCError)?.missingSessionID == pending.sessionID || error is OCMockupReview.NotAdmitted,
               (try? store(nil)) != nil { clearSubmission() }
            problem = (error as? OCMockupReview.NotAdmitted)?.localizedDescription ?? OCServerSelection.explain(error)
            return false
        }
    }

    private func changed() {
        clearSubmission()
        problem = nil
        keep()
    }

    private func clearSubmission() {
        guard let pending = submission else { return }
        submission = nil
        if pending.files == nil { try? FileManager.default.removeItem(at: snapshotFile) }
    }

    /// Everything here outlives the open artifact, also a comment that isn't finished.
    private func keep() { try? store(submission) }

    private func store(_ pending: Submission?) throws {
        let draft = part.flatMap { canAdd ? OCArtifactNote(id: editing ?? UUID(), part: $0, text: text) : nil }
        guard !notes.isEmpty || draft != nil || pendingApproval != nil else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        let kept = try Kept(notes: notes, draft: draft, submission: pending, review: draftReview,
                            publicationUpdated: draftPublicationUpdated, approval: pendingApproval)
            .mappingNotes { try $0.mappingPart { try $0.forDraft() } }
        try Self.writeDraft(kept, to: file)
    }

    static func writeDraft(_ value: some Encodable, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(value)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #endif
    }

    // MARK: What changed

    /// What the artifact said when its comments left, until the changed one has been seen.
    private static var sentAbout: [URL: [String: String]] = [:]

    func remember(_ files: [String: String]) { Self.sentAbout[file] = files }

    func before(_ path: String, now: String) -> String? {
        guard let text = Self.sentAbout[file]?[path], text != now else { return nil }
        Self.sentAbout[file] = nil
        return text
    }

    // MARK: On the page

    func number(_ part: OCArtifactPart) -> Int? {
        notes.firstIndex { $0.part.sits(on: part) }.map { $0 + 1 }
    }

    func isChosen(_ other: OCArtifactPart) -> Bool { part?.sits(on: other) == true }

    func marks(line: Color, ink: Color) -> OCPageMarks {
        var marks = notes.enumerated().compactMap { index, note -> OCPageMarks.Mark? in
            guard note.part.kind != .wholePage else { return nil }
            return .init(part: note.part, number: index + 1, chosen: note.id == editing,
                         label: String(localized: "Comment \(index + 1): \(note.text)"), key: note.id.uuidString)
        }
        if editing == nil, let part, part.kind != .wholePage { marks.append(.init(part: part, chosen: true, key: "draft")) }
        return .init(picking: picking && !sending, marks: marks, line: line.ocHex, ink: ink.ocHex)
    }

    func take(_ mark: OCPageMark, path: String) {
        switch mark {
        case .part(let row): if picking, let part = OCArtifactPart(page: row, path: path) { choose(part) }
        case .open(let number): open(number - 1)
        case .openPin(let id):
            if let index = notes.firstIndex(where: { $0.id == id }) { open(index) }
        case .placements(let values):
            visiblePath = path
            locations = values
        case .scroll, .showSlide, .openVisitor, .visitorPlacements: break
        }
    }

    func placement(of part: OCArtifactPart) -> OCPageMark.Placement? {
        if let visiblePath, part.path != visiblePath, part.location != nil || part.view != nil { return .otherView }
        return locations[editing?.uuidString ?? "draft"]
    }
}

extension Color {
    /// As a style sheet writes it.
    var ocHex: String {
        let color = resolve(in: EnvironmentValues())
        func part(_ value: Float) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x%02x", part(color.red), part(color.green), part(color.blue), part(color.opacity))
    }

    static func ocMark(_ scheme: ColorScheme) -> Color { Color(duetHex: scheme == .dark ? 0xE58A68 : 0xB4552F) }
    static func ocMarkInk(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(duetHex: 0x1B0E08) : .white }
}

/// Separate interaction channel for pins left by visitors, not owner notes.
struct OCVisitorPageContext {
    struct Pin: Equatable {
        let mark: OCPageMarks.Visitor
        let source: OCVisitorCommentsAPI.SourceWitness
    }

    let pins: [Pin]
    let state: OCVisitorPinState
    let reveal: Int
    let dismiss: () -> Void
    let open: (String) -> Void
}

/// Evidence from the visible reader. A departing reader must not clear its replacement's report.
@MainActor @Observable final class OCVisitorPinState {
    private(set) var locations: [String: Bool] = [:]
    private(set) var paper: UInt32?
    private var reader: UUID?

    func show(_ reader: UUID, locations: [String: Bool], paper: UInt32? = nil) {
        self.reader = reader
        if self.locations != locations { self.locations = locations }
        if self.paper != paper { self.paper = paper }
    }

    func clear(_ reader: UUID? = nil) {
        guard reader == nil || self.reader == reader else { return }
        self.reader = nil
        if !locations.isEmpty { locations = [:] }
        if paper != nil { paper = nil }
    }
}

extension EnvironmentValues {
    @Entry var ocVisitorPage: OCVisitorPageContext?
}

/// A numbered comment on the part it is about.
private struct OCCommentPin: View {
    let number: Int
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text(number, format: .number)
                .font(.footnote.weight(.semibold)).foregroundStyle(Color.ocMarkInk(scheme))
                .ocIconSize()
                .frame(minWidth: 26, minHeight: 26)
                .background(Color.ocMark(scheme), in: .capsule)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Comment \(number)")
        .accessibilityHint("Opens the comment")
    }
}

/// Lets a part that the app draws itself be commented on, as the parts of a page can.
struct OCCommentable: ViewModifier {
    /// Nothing for what can't have a comment of its own.
    let part: OCArtifactPart?
    /// How far the frame around a chosen part stands off.
    var gap: CGFloat = 6
    var showsPin = true
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let number = showsPin ? part.flatMap { comments?.number($0) } : nil
        let chosen = part.map { comments?.isChosen($0) == true } ?? false
        content
            .overlay {
                if chosen {
                    RoundedRectangle(cornerRadius: 10).fill(Color.ocMark(scheme).opacity(0.12))
                        .strokeBorder(Color.ocMark(scheme), lineWidth: 2)
                        .padding(-gap)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if let comments, comments.picking, let part {
                    Button { comments.choose(part) } label: { Color.clear.contentShape(.rect) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Comment on \(part.title)")
                }
            }
            .overlay(alignment: .topTrailing) {
                if showsPin, let comments, let number {
                    OCCommentPin(number: number) { comments.open(number - 1) }.offset(x: 14, y: -16)
                }
            }
    }
}

/// Comments on spots of a picture.
struct OCCommentableSpots: ViewModifier {
    let path: String
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.overlay {
            if let comments {
                GeometryReader { space in
                    ZStack {
                        if comments.picking {
                            Color.clear.contentShape(.rect)
                                .gesture(SpatialTapGesture().onEnded { tap in
                                    comments.choose(part(x: tap.location.x / space.size.width, y: tap.location.y / space.size.height))
                                })
                                .accessibilityLabel("Comment on the middle of the picture")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { comments.choose(part(x: 0.5, y: 0.5)) }
                        }
                        if comments.editing == nil, let chosen = comments.part, let spot = Self.spot(chosen, path) {
                            Circle().fill(Color.ocMark(scheme).opacity(0.2)).strokeBorder(Color.ocMark(scheme), lineWidth: 2)
                                .frame(width: 30, height: 30)
                                .position(x: spot.x * space.size.width, y: spot.y * space.size.height)
                                .allowsHitTesting(false)
                        }
                        ForEach(Array(comments.notes.enumerated()), id: \.element.id) { index, note in
                            if let spot = Self.spot(note.part, path) {
                                OCCommentPin(number: index + 1) { comments.open(index) }
                                    .position(x: spot.x * space.size.width, y: spot.y * space.size.height)
                            }
                        }
                    }
                }
            }
        }
    }

    private func part(x: Double, y: Double) -> OCArtifactPart {
        let (x, y) = (min(max(x, 0), 1), min(max(y, 0), 1))
        return .init(kind: .spot, quote: "",
                     place: "\(Int((x * 100).rounded()))% from the left and \(Int((y * 100).rounded()))% from the top",
                     path: path, anchor: String(format: "%.4f,%.4f", x, y))
    }

    private static func spot(_ part: OCArtifactPart, _ path: String) -> CGPoint? {
        let numbers = part.anchor.split(separator: ",").compactMap { Double($0) }
        guard part.kind == .spot, part.path == path, numbers.count == 2 else { return nil }
        return CGPoint(x: numbers[0], y: numbers[1])
    }
}

/// Writes a comment, or shows how many wait and sends them.
struct OCCommentDock: View {
    @Bindable var comments: OCArtifactComments
    var reviewPath: String? = nil
    var workspace: OCWorkspace? = nil
    var directory: String? = nil
    var editorAvailable = true
    let send: () -> Void
    @Environment(\.duetPalette) private var palette
    @FocusState private var writing: Bool

    var body: some View {
        OCArtifactDock {
            if let pending = comments.pendingReview {
                reviewReceipt(pending.version)
            } else if let part = comments.part {
                editor(part)
            } else if let reviewPath, comments.picking {
                reviewPicking(.wholePage(reviewPath))
            } else if !comments.notes.isEmpty {
                waiting
            } else if comments.picking {
                #if os(macOS)
                Text("Click anywhere, or select some words.")
                #else
                Text("Tap anywhere, or select some words.")
                #endif
            }
        }
        .accessibilityIdentifier("artifacts.comments")
        .modifier(OCArtifactBackLayer(layer: .ownerEditor, active: writing || comments.picking) {
            if writing { writing = false }
            else { comments.picking = false }
        })
    }

    private func reviewReceipt(_ version: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if comments.sending {
                ProgressView("Sending comments…").font(.subheadline)
            } else {
                Text("Couldn’t confirm your comments on version \(version). Retry to check if they reached the chat.")
                    .foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                OCMockupDockButton("Retry", style: .main, action: send)
                    .accessibilityIdentifier("artifacts.comments.send")
            }
        }
    }

    private func editor(_ part: OCArtifactPart) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("About \(Text(verbatim: part.title).fontWeight(.semibold).foregroundStyle(palette.ink))")
                .font(.subheadline).foregroundStyle(palette.muted).lineLimit(reviewPath == nil ? 1 : nil)
                .fixedSize(horizontal: false, vertical: reviewPath != nil)
            if part.kind != .wholePage, let placement = comments.placement(of: part) {
                Text(placement.explanation).font(.caption).foregroundStyle(palette.muted)
            }
            TextField("What should change?", text: $comments.text, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...6)
                .focused($writing)
                .accessibilityIdentifier("artifacts.comments.text")
            if reviewPath != nil {
                reviewEditorActions(part)
            } else {
                HStack {
                    if comments.editing == nil {
                        OCArtifactDockButton("Cancel", role: .cancel) { comments.cancel() }
                    } else {
                        OCArtifactDockButton("Delete", role: .destructive) { comments.remove() }
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        microphone
                        OCArtifactDockButton(comments.editing == nil ? "Add comment" : "Save", main: true) { comments.add() }
                            .disabled(!comments.canCommitComment)
                            .accessibilityIdentifier("artifacts.comments.add")
                    }
                }
            }
            if comments.dictation.recording.control.canRetry, let workspace {
                OCDictationKeptBar(dictation: comments.dictation.recording, enabled: editorAvailable,
                                   idPrefix: "artifacts.comments.dictation", retry: { [weak comments] in
                    guard let comments else { return }
                    comments.dictation.retry(workspace: workspace,
                                             settled: { [weak comments] in comments?.releaseDictation() })
                })
            }
        }
        // Not while words are being selected: the keyboard would take the selection away.
        .onChange(of: part.anchor, initial: true) { if part.kind != .words { writing = true } }
    }

    private func reviewEditorActions(_ part: OCArtifactPart) -> some View {
        let editing = comments.editing != nil
        let title: LocalizedStringKey = editing ? "Save" : part.kind == .wholePage ? "Add note" : "Add comment"
        // Leave the mic and the primary label enough room in the existing row.
        // Otherwise each half starts the same width and the mic makes Add comment wrap.
        return OCMockupDockRow {
            if editing {
                OCMockupDockButton("Delete", role: .destructive, expands: !showsMicrophone) { comments.remove() }
            } else {
                OCMockupDockButton("Cancel", role: .cancel, expands: !showsMicrophone) { comments.cancel() }
            }
            HStack(spacing: 4) {
                microphone
                OCMockupDockButton(title, style: .main) { comments.add() }
                    .disabled(!comments.canCommitComment)
                    .accessibilityIdentifier("artifacts.comments.add")
            }
        }
    }

    private var showsMicrophone: Bool { directory != nil && workspace?.offersArtifactDictation == true }

    @ViewBuilder private var microphone: some View {
        if showsMicrophone, let workspace, let directory, let destination = comments.dictationDestination {
            let generation = comments.editorGeneration
            OCArtifactMicrophone(workspace: workspace, directory: directory, draft: comments.dictation,
                                 destination: destination, enabled: editorAvailable,
                                 isCurrent: { comments.part != nil && comments.editorGeneration == generation },
                                 retain: { [weak comments] in comments?.retainDictation() },
                                 settled: { [weak comments] in comments?.releaseDictation() })
                .id(generation)
        }
    }

    private func reviewPicking(_ wholePage: OCArtifactPart) -> some View {
        let count = comments.notes.count
        return VStack(alignment: .leading, spacing: 8) {
            if let problem = comments.problem {
                Text("Your comments weren’t sent. \(problem)").font(.subheadline).foregroundStyle(palette.warn)
            }
            reviewPickingPrompt(count)
                .fixedSize(horizontal: false, vertical: true)
            if comments.sending { ProgressView("Sending comments…").font(.subheadline) }
            OCMockupDockRow {
                OCMockupDockButton("Cancel", style: .text, role: .cancel, expands: false) { comments.picking = false }
                OCMockupDockButton(comments.number(wholePage) == nil ? "Add a note" : "View note",
                                   style: .text, expands: false) { comments.choose(wholePage) }
                if count > 0 {
                    OCMockupDockButton("Send to chat", style: .main, action: send)
                        .accessibilityIdentifier("artifacts.comments.send")
                }
            }
            .disabled(comments.sending)
        }
    }

    private func reviewPickingPrompt(_ count: Int) -> Text {
        #if os(macOS)
        if count == 0 { return Text("Click a part to add a comment.") }
        return count == 1 ? Text("1 comment · Click another part to add more.")
            : Text("\(count) comments · Click another part to add more.")
        #else
        if count == 0 { return Text("Tap a part to add a comment.") }
        return count == 1 ? Text("1 comment · Tap another part to add more.")
            : Text("\(count) comments · Tap another part to add more.")
        #endif
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem = comments.problem {
                Text("Your comments weren’t sent. \(problem)").font(.subheadline).foregroundStyle(palette.warn)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { count; Spacer(minLength: 8); actions }
                VStack(alignment: .leading, spacing: 8) { count; HStack(spacing: 8) { actions } }
            }
        }
    }

    private var count: some View {
        Menu {
            ForEach(Array(comments.notes.enumerated()), id: \.element.id) { index, note in
                Button("\(index + 1). \(note.text)") { comments.open(index) }
            }
        } label: {
            Text(comments.notes.count == 1 ? "1 comment" : "\(comments.notes.count) comments").lineLimit(1)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityHint("Opens the comment list")
    }

    @ViewBuilder private var actions: some View {
        if !comments.picking { OCArtifactDockButton("Add more") { comments.picking = true } }
        OCArtifactDockButton("Send to chat", main: true, action: send)
            .disabled(comments.sending)
            .accessibilityIdentifier("artifacts.comments.send")
    }
}

struct OCArtifactDock<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        content
            .font(.callout)
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(palette.surface, in: .rect(cornerRadius: 26))
            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(palette.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
            .frame(maxWidth: 420)
            .padding(.horizontal, 12).padding(.bottom, 12)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .contain)
    }
}

struct OCArtifactDockButton: View {
    let title: LocalizedStringKey
    let role: ButtonRole?
    let main: Bool
    let action: () -> Void
    @Environment(\.duetPalette) private var palette

    init(_ title: LocalizedStringKey, role: ButtonRole? = nil, main: Bool = false, action: @escaping () -> Void) {
        (self.title, self.role, self.main, self.action) = (title, role, main, action)
    }

    var body: some View {
        Button(role: role, action: action) {
            Text(title).fontWeight(.semibold).lineLimit(1)
                .foregroundStyle(main ? palette.primaryButtonForeground : role == .destructive ? .red : palette.ink)
                .padding(.horizontal, 18).frame(minHeight: 44)
                .background(main ? palette.primaryButtonBackground : palette.subtle, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(OCDockButton())
    }
}

struct OCDockButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
}

/// Comments as they show in the owner's own message.
struct OCSentCommentsView: View {
    let sent: OCSentComments
    let ink: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Comments on \(Text(verbatim: sent.title).fontWeight(.semibold))").font(.footnote).opacity(0.8)
            ForEach(Array(sent.notes.enumerated()), id: \.element.id) { index, note in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(index + 1, format: .number)
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.ocMarkInk(scheme))
                        .frame(minWidth: 22, minHeight: 22)
                        .background(Color.ocMark(scheme), in: .capsule)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: note.part.title).font(.footnote).lineLimit(2).opacity(0.8)
                        Text(verbatim: note.text)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .foregroundStyle(ink)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What an open artifact can do beyond its own page.
@MainActor struct OCArtifactActions {
    let workspace: OCWorkspace
    let profile: String
    let channelColor: String?
    /// Missing for a file, which no chat claims.
    var openChat: (() -> Void)?
    let chat: @MainActor () async throws -> String
    let questions: @MainActor (String) async throws -> [String]
    let send: @MainActor (OCArtifactComments.Submission) async throws -> Void
    let answerChat: @MainActor () async throws -> String
    let sendAnswers: @MainActor (OCArtifactAnswers.Submission) async throws -> Void
    let arriveAtReview: @MainActor (String) async -> Void
    let canOfferReview: @MainActor () -> Bool
    let reviewDeliveryRevision: @MainActor () -> UInt64
    let confirmsReviewDelivery: @MainActor () async throws -> Bool
    var changed: (String?) -> Void = { _ in }

    /// `arrive` brings the open chat into view.
    init(workspace: OCWorkspace, item: OCArtifactItem, arrive: @escaping () -> Void,
         reviewArrived: (() -> Void)? = nil,
         changed: @escaping (String?) -> Void = { _ in }) {
        let show = { (chat: String) in
            await workspace.open(chat)
            if workspace.activeID == chat { arrive() }
        }
        let chat: @MainActor () async throws -> String = { try await workspace.chat(of: item) }
        self.workspace = workspace
        profile = workspace.profile
        channelColor = workspace.channelColor(of: item)
        self.changed = changed
        self.chat = chat
        canOfferReview = { workspace.showsArtifactDelivery(item.delivery) }
        reviewDeliveryRevision = { workspace.mockupDeliveryRevision }
        confirmsReviewDelivery = { try await workspace.confirmsMockupDelivery(item.delivery) }
        arriveAtReview = { session in
            if case .published(let id) = item.source { workspace.mockupReviewsChanged(id) }
            await workspace.open(session)
            if workspace.activeID == session { (reviewArrived ?? arrive)() }
        }
        answerChat = { try await workspace.chat(of: item, presentedIn: item.presentingChat) }
        sendAnswers = { submission in
            try await workspace.sendArtifactPrompt(in: submission.sessionID, id: submission.messageID, text: submission.text,
                                                   leaving: submission.questions)
        }
        questions = { try await workspace.client.openAgentQuestions(in: $0) }
        send = { submission in
            try await workspace.sendComments(submission)
            await show(submission.sessionID)
        }
        if item.session != nil {
            openChat = {
                Task {
                    do { await show(try await chat()) }
                    catch { workspace.error = OCServerSelection.explain(error) }
                }
            }
        }
    }
}

extension OCWorkspace {
    /// The color of the channel an artifact belongs to, so its colors are the same in the list and beside the chat.
    func channelColor(of item: OCArtifactItem) -> String? {
        let channels = sessions.filter { $0.isSidebarRoot && $0.archivedAt == nil }
        let home = channels.first { item.workspace != nil ? $0.sidebarTitle == item.workspace : $0.id == item.session }
        // An artifact opened from a chat doesn't name its channel. A task's work belongs to the open one.
        return (home ?? (item.workspace == nil ? channels.first { $0.id == selectedChannelID } : nil))?.appearance.color
    }

    /// The main conversation behind an artifact. A task's work belongs to the chat that started the task.
    func chat(of item: OCArtifactItem, presentedIn: String? = nil) async throws -> String {
        if let session = presentedIn ?? item.session {
            guard let root = try await OCArtifactLibrary(api: api).activeRoot(of: session, sessions: sessions) else {
                throw OCError("The chat that made this is archived or deleted.")
            }
            return root.id
        }
        if case .file(let directory, _) = item.source {
            // Several channels can work in one folder. The open one comes first.
            let channels = sessions.filter { $0.isSidebarRoot && $0.archivedAt == nil && $0.directory == directory }
            if let channel = channels.first(where: { $0.id == selectedChannelID }) ?? channels.first { return channel.id }
        }
        guard let open = selectedChannelID else { throw OCError("Open a chat first.") }
        return open
    }

    func sendComments(_ submission: OCArtifactComments.Submission) async throws {
        try await sendArtifactPrompt(in: submission.sessionID, id: submission.messageID, text: submission.comments.prompt,
                                     comments: submission.comments, leaving: submission.questions ?? [])
    }

    func sendArtifactPrompt(in chat: String, id: String, text: String, comments: OCSentComments? = nil,
                            leaving questions: [String] = []) async throws {
        try await client.send(chat, messageID: id, text: text, delivery: .steer, offers: offers(in: chat),
                              comments: comments, leavingQuestions: .only(questions))
    }
}
