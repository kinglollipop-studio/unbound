import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import ImageIO

struct OCTranscriptPosition: Equatable {
    static let tailTouchSlop: CGFloat = 8
    struct TailContact: Equatable {
        let viewport: CGFloat
        let bottomInset: CGFloat
        /// Where the end was then.
        let end: CGFloat
        var furthest: CGFloat
    }

    let content: CGFloat
    let viewport: CGFloat
    let width: CGFloat
    let bottomInset: CGFloat
    let clipped: Bool
    let pastEnd: Bool
    var needsAlignment: Bool { clipped || pastEnd }
    let nearBottom: Bool
    /// More than half a screen from the end.
    let isAway: Bool

    let readingOffset: CGFloat?
    let tailContact: TailContact?

    /// `more` tells that the conversation goes on below what is laid out, so its end isn't here.
    init(_ geometry: ScrollGeometry, following: Bool = true, more: Bool = false, contentHeight: CGFloat? = nil) {
        let insets = geometry.contentInsets
        let realHeight = contentHeight ?? geometry.contentSize.height
        content = realHeight.rounded()
        viewport = (geometry.visibleRect.height - insets.top - insets.bottom).rounded()
        width = geometry.visibleRect.width.rounded()
        bottomInset = insets.bottom.rounded()
        // The visible rect includes the keyboard, composer and floating dock.
        let distance = realHeight + insets.bottom - geometry.visibleRect.maxY
        clipped = more || distance > 1
        // A keyboard dismissal can briefly leave the viewport *beyond* the
        // bottom. Short, top-aligned conversations are already in bounds.
        pastEnd = !more && viewport > 0 && geometry.contentOffset.y + insets.top > max(0, content - viewport) + 2
        // A finger can pull the end up a good part of the screen, and the reader is still at the end then.
        nearBottom = !more && viewport > 0 && distance < 64 &&
            geometry.contentOffset.y + insets.top < max(0, content - viewport) + max(64, viewport / 2)
        isAway = viewport > 0 && (more || distance > max(64, viewport / 2))
        let offset = Self.inBoundsOffset(geometry, contentHeight: realHeight)
        tailContact = !clipped && viewport > 0
            ? TailContact(viewport: viewport, bottomInset: bottomInset, end: offset, furthest: offset) : nil
        // Freeze the actual visible origin when a bubble expands between a
        // size update and the next scroll-to-bottom, without tracking every
        // pixel while the reader scrolls through earlier messages.
        if following, viewport > 0 {
            readingOffset = max(0, min(content - viewport, (geometry.contentOffset.y + insets.top).rounded()))
        } else {
            readingOffset = nil
        }
    }

    static func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
        Self(geometry).nearBottom
    }

    var tailOffset: CGFloat? {
        guard !clipped, viewport > 0 else { return nil }
        return max(0, content - viewport)
    }

    func confirmedTail(contentHeight: CGFloat) -> CGFloat? {
        guard !pastEnd, abs(contentHeight - content) <= 1 else { return nil }
        return tailOffset
    }

    /// Show the newest reply, not the padding or cards below it at the expense of its first line.
    func followingOffset(newestReply: CGRect?, contentHeight: CGFloat? = nil) -> CGFloat {
        let end = max(0, (contentHeight ?? content) - viewport)
        guard let newestReply else { return end }
        let margin = newestReply.height > viewport ? OCOpenedPart.margin : 0
        return min(end, max(0, newestReply.minY - margin))
    }

    // Do not replace a Latest jump that has not reached the end yet.
    var typingHandoffOffset: CGFloat? { needsAlignment ? nil : readingOffset }

    /// A growing reply can move the end after the swipe reached it. Don't count an upward move as reaching it.
    func resumesFollowing(from reached: TailContact?, at offset: CGFloat) -> Bool {
        if !clipped { return true }
        guard let reached, reached.viewport == viewport, reached.bottomInset == bottomInset else { return false }
        // Ignore incidental motion only if this swipe actually touched the end.
        guard offset >= reached.furthest - Self.tailTouchSlop else { return false }
        // Whoever read on through what came after that end, and stopped before the new one, is reading.
        return offset <= reached.end + Self.tailTouchSlop || nearBottom
    }

    /// Discard bounce. Don't reconstruct this from individually rounded layout sizes.
    static func inBoundsOffset(_ geometry: ScrollGeometry, contentHeight: CGFloat? = nil) -> CGFloat {
        let insets = geometry.contentInsets
        let end = (contentHeight ?? geometry.contentSize.height) - geometry.visibleRect.height + insets.top + insets.bottom
        return max(0, min(end, geometry.contentOffset.y + insets.top))
    }
}

/// Keeps the old scroll limit for the layout that removes outgoing handoff prose.
/// The transcript itself is always measured and placed at its natural size.
struct OCTranscriptFoldTail: Layout {
    let minimum: CGFloat
    /// What someone reads just above the end, as the page's height down to the bottom of their screen, at this width.
    /// When something below goes away, like the working line, the page stays that tall so their text isn't pulled down.
    var reading = CGSize.zero
    /// The most empty space that may leave: a few lines of the text stay. Without them, as after an undo, there is
    /// nothing to hold.
    var spare: CGFloat = 0

    static func padding(before: CGSize, after: CGSize) -> CGFloat {
        before.width == after.width ? max(0, before.height - after.height) : 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(.init(width: proposal.width, height: nil))
        let held = abs(size.width - reading.width) < 1 && reading.height - size.height <= spare ? reading.height : 0
        return .init(width: size.width, height: max(minimum, held, size.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
    }
}

private struct OCTranscriptFoldPage: Equatable {
    let size: CGSize
    let latest: String?
    let finishedReply: Bool
    let visibleParts: Set<String>
    let watches: Bool
    let folds: Set<String>
}

private struct OCTranscriptFoldMotion {
    static let duration = 0.28
    let id = UUID()
    let latest: String
    let width: CGFloat
}

struct OCTranscriptOrigin: Equatable {
    let top: CGFloat
    let inBounds: CGFloat?
    let returningEnd: Bool
    let content: CGFloat
    let size: CGSize
    let insets: EdgeInsets
    let viewport: CGFloat

    func reshaped(from old: Self) -> Bool { size != old.size || insets != old.insets || viewport != old.viewport }

    /// Infer a non-touch move only from stable in-bounds geometry. While
    /// following, moving down is not evidence that the reader left the end.
    func scrolled(from old: Self, following: Bool = false) -> Bool {
        guard !reshaped(from: old), content == old.content, content > viewport + 1 else { return false }
        let end = content - viewport
        guard top >= -2, top <= end + 2, old.top >= -2, old.top <= end + 2 else { return false }
        if following { return old.top - top > 0.5 && top < end - 2 }
        return abs(top - old.top) > 0.5 && (top > old.top || top < end - 2)
    }
}

private struct OCTranscriptFill: Equatable {
    let ready: Bool
    let generation: Int
    let maskVersion: UUID
}

private struct OCVisibleDelivery: Equatable {
    let ids: [String]
    let maskVersion: UUID
}

struct OCTranscriptArrival: Equatable {
    let id: String?
    let reply: Bool
    let loaded: Bool
    let active: Bool
    let maskVersion: UUID
    var unfinished = false

    static func newest(in items: [OCInternalMessages.Item], shown: Set<String>) -> OCMessage? {
        items.last { item in
            let row = item.first
            guard item.displayedMessage != nil, shown.contains(row.id) else { return false }
            switch row.type {
            case "user": return !OCInternalMessages.isHandoff(row)
            case "assistant": return row.hasConversationContent
            default: return false
            }
        }?.first
    }
}

struct OCTranscriptArrivalState {
    private var previous: OCTranscriptArrival? { didSet { if previous?.id != oldValue?.id { earlier = nil } } }
    private var hidden: Set<String> = []
    /// What came before the newest message when that was last here.
    private var earlier: Set<String>?

    var latestID: String? { previous?.id }

    mutating func receive(_ after: OCTranscriptArrival, in rows: [OCMessage], removed: Set<String>,
                          savedEnd: String? = nil) -> OCTranscriptArrival? {
        guard after.loaded else { return nil }
        let restored = after.id.map(hidden.contains) == true
        hidden = removed
        defer {
            if earlier == nil, let last = previous?.id, let index = rows.firstIndex(where: { $0.id == last }) {
                earlier = Set(rows[..<index].map(\.id))
            }
        }
        if previous == nil, let savedEnd, !removed.contains(savedEnd), rows.contains(where: { $0.id == savedEnd }) {
            previous = OCTranscriptArrival(id: savedEnd, reply: false, loaded: true, active: false, maskVersion: after.maskVersion)
        }
        guard let before = previous else { previous = after; return nil }
        guard let id = after.id, before.id != id, !removed.contains(id) else {
            if before.id == after.id { previous = after }
            return nil
        }
        // A message that was only here for a moment, such as one still being sent, leaves the one before it as the
        // newest again. That one has been here all along, so it must not show itself from its first line.
        if earlier?.contains(id) == true, before.id.map({ old in rows.contains { $0.id == old } }) != true {
            previous = after
            return nil
        }
        // Keep the forward baseline when a row is folded or masked. Both the
        // hidden predecessor and the new visible row keep their native positions.
        if let old = before.id, let oldIndex = rows.firstIndex(where: { $0.id == old }),
           let newIndex = rows.firstIndex(where: { $0.id == id }), newIndex <= oldIndex { return nil }
        previous = after
        return restored ? nil : before
    }
}

/// The exact message and part an answer quotes.
struct OCQuotedTarget: Equatable {
    let messageID: String
    let partID: String

    init(_ reply: OCReplyTo) {
        messageID = reply.messageID
        partID = reply.partID
    }

    init(messageID: String, partID: String) {
        self.messageID = messageID
        self.partID = partID
    }
}

struct OCTranscriptDeparture {
    var wentAway = false
    var clipped = false

    mutating func jump(to id: String, in messages: [OCMessage], also known: Set<String> = [],
                       nearBottom: Bool?) throws {
        guard known.contains(id) || messages.contains(where: { $0.id == id }) else { throw OCThread.unavailableQuote }
        // A jump starting at the end is recorded only when the scroll actually leaves it.
        wentAway = nearBottom == false
    }
}

@MainActor
final class OCTranscriptLayout {
    var current: OCTranscriptPosition?
    fileprivate var foldPage: OCTranscriptFoldPage?
    /// The end as last seen by this swipe, before later words can move it down.
    var reachedTail: OCTranscriptPosition.TailContact?
    /// The newest visible reply can grow without pushing its first line past the header.
    var leadingReply: String?
    var newestReplyFrame: (id: String, bounds: CGRect, finished: Bool)?
    /// What is actually rendered, even when the forward arrival baseline
    /// still refers to a later row that has just been folded away.
    var visibleEnd: OCTranscriptArrival?
    var arrival = OCTranscriptArrivalState()
    var freshArrival = false
    var arrivalMotionUntil: ContinuousClock.Instant?
    var followingSwipe: (reply: String?, offset: CGFloat)?
    var draggedTranscript = false
    /// When the reader last moved the conversation themselves.
    var dragged: Date?
    /// The leading reply while it is shown from its first line to its last, and since when.
    private var wholeReply: (id: String, since: ContinuousClock.Instant)?
    func showsWhole(_ reply: String?) {
        guard let reply else { return wholeReply = nil }
        if wholeReply?.id != reply { wholeReply = (reply, .now) }
    }
    /// An opening chat has its message box a moment later, and nobody has read anything by then.
    var hasReadReply: Bool {
        wholeReply.map { $0.id == leadingReply && $0.since.advanced(by: .milliseconds(500)) <= .now } == true
    }
    var leadingBounds: CGRect? {
        guard let reply = newestReplyFrame, reply.id == leadingReply else { return nil }
        return reply.bounds
    }
    var quoteLookup: Task<Void, Never>?
    /// The first visible point of the conversation.
    var top: CGFloat = 0
    /// The end before a new reply replaces the return anchor.
    var returningEndOffset: CGFloat?
    let rows = OCReadingRows()
    /// The line at the top edge of someone who isn't at the end. It stays there whatever changes around it.
    var line: OCReadingPlace?
    /// The reader is somewhere here, so a place saved from an earlier visit no longer counts.
    var placed = false
    /// The message of that place can't be found, so what was below it has to do.
    var searched = false
    /// The rows that are laid out, out of all of them. Nil lays out everything.
    var span: OCTranscriptSpan?
    var part = OCTranscriptSpan.Part()
    var items: [OCInternalMessages.Item] = []
    /// Lays out more rows below while the reader gets closer to the last one.
    var room: Task<Void, Never>?
    /// Where the conversation was told to scroll, until it gets there.
    private var goal: (y: CGFloat, glides: Bool, until: ContinuousClock.Instant)?
    /// Until then a change of shape, size, focus or app-driven offset may still arrive in pieces.
    private var settlingUntil = ContinuousClock.now
    var scrollPhase = ScrollPhase.idle
    /// A delayed look for earlier rows after a non-touch scroll comes to rest.
    var earlierLook: Task<Void, Never>?
    /// Where the reader's finger or scroll wheel began, to tell a deliberate move toward the end.
    var swipeStart: CGFloat?
    /// Until then a jump goes to a message whose place only the scroll view knows. The line is wherever that ends.
    var jumping = ContinuousClock.now
    /// The reader asked for that message. A question card shows itself, and their own place stays what it was.
    var jumpChooses = true
    /// Until then the page is taking another width, so the end is put back at once, without a glide.
    var turning = ContinuousClock.now
    /// The page has its new width, and the newest reply hasn't told yet where it is now.
    var awaitsReply = false
    /// How wide that reply was when the page last changed.
    var replyWidth: CGFloat?
    /// A tap froze a conversation that was following its end, and the reader hasn't scrolled since.
    var paused = false
    /// Until then the reader's own tap is opening or folding something, and the page takes the height that gives it.
    var tapped = ContinuousClock.now
    /// Follows the end again after a tap that opened nothing.
    var tap: Task<Void, Never>?
    var gapFrame: (id: String, bottom: CGFloat)?
    /// Heights that decide how many lines the message shows.
    var height: CGFloat = 0, header: CGFloat = 0, composer: CGFloat = 0, message: CGFloat = 0
    /// Which text size the measured message field belongs to.
    var messageType: DynamicTypeSize?
    func setMessage(_ height: CGFloat, type: DynamicTypeSize) {
        messageType = type
        message = height
    }
    func clearMessage(type: DynamicTypeSize) {
        guard messageType == type else { return }
        message = 0
        messageType = nil
    }
    /// The quote and attachments above the message: their own height, and how much of it shows.
    var extras: CGFloat = 0, extrasShown: CGFloat = 0
    /// The same for what went wrong, at the accessibility text sizes.
    var notices: CGFloat = 0, noticesShown: CGFloat = 0
    let parts = OCOpenedParts()
    /// The card that opened at its first line and still rests there.
    var card: String?
    var questionFrames: [String: CGRect] = [:]
    /// An open question the reader could see before the viewport changed.
    var resizingQuestion: String?
    /// Cards that were there when the reader last scrolled. They stay where the reader leaves them.
    var seenCards: Set<String> = []
    /// Brings a card's field back above the keyboard once the screen has settled.
    var settling: Task<Void, Never>?

    /// The top edge, or where it is about to be.
    var heading: CGFloat {
        guard let goal, .now < goal.until else { return top }
        return goal.y
    }
    var glides: Bool { goal.map { $0.glides && .now < $0.until } == true }

    func head(for y: CGFloat, glides: Bool) {
        goal = (y, glides, .now.advanced(by: .milliseconds(1_200)))
    }

    /// The layout is changing, so nearby offset updates belong to the app, not the reader.
    func settle(for duration: Duration = .milliseconds(250)) {
        let until = ContinuousClock.now.advanced(by: duration)
        if until > settlingUntil { settlingUntil = until }
    }

    var isSettling: Bool { .now < settlingUntil }

    /// False when the top moved without having been told to. A commanded move keeps its goal
    /// until it gets there, even when other callbacks arrive first.
    func arrived(at top: CGFloat) -> Bool {
        let previous = self.top
        self.top = top
        guard let goal else { return false }
        let reached = abs(goal.y - top) <= 1
        let expired = .now >= goal.until
        // A spring may overshoot the target; only a move back on the same
        // side, outside a native animation, interrupts the requested move.
        let sameSide = (top < goal.y && previous < goal.y) || (top > goal.y && previous > goal.y)
        let away = scrollPhase == .idle && sameSide && abs(goal.y - top) > abs(goal.y - previous) + 2
        if reached || expired || away { self.goal = nil }
        return !away
    }

    func stopHeading() { goal = nil }

    func stopTap() {
        tap?.cancel()
        tap = nil
    }
}

/// Lets an update move in when it arrives before the reader's eyes, and tells how much taller or shorter
/// it made its message, and where that starts.
private struct OCUpdatedMessage: ViewModifier {
    private struct Arrival: Equatable {
        let updates: [OCMessageUpdate]
        /// The conversation is being followed. What it reads when it opens or reconnects is simply there.
        let live: Bool
    }
    private struct Measurement: Equatable {
        let id: String
        let aliases: [String]
        let frame: CGRect
        let handoffCount: Int
        let newestReply: String?
        let newestReplyFinished: Bool
        let maskVersion: UUID
    }

    let id: String
    var aliases: [String] = []
    let updates: [OCMessageUpdate]
    let live: Bool
    var handoffCount = 0
    var newestReply: String?
    var newestReplyFinished = false
    var measuredReply: ((String, CGRect, Bool) -> Void)?
    let maskVersion: UUID
    let rows: OCReadingRows
    /// The part of the conversation on screen.
    let shown: () -> ClosedRange<CGFloat>
    /// The highest place where that may have happened, and how much taller it got.
    let grew: (CGFloat, CGFloat) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocWindowCovered) private var covered
    /// The new state takes a second to open, and text can take a few passes to reach its height.
    @State private var settles = Date.distantPast
    @State private var place = Place()
    @State private var row = OCReadingRows.Row()
    @State private var movement: OCUpdateMovement?

    @MainActor private final class Place { var frame = CGRect.zero }

    func body(content: Content) -> some View {
        content
            .ocReadingTexts(in: row)
            .environment(\.ocUpdateMovement, movement)
            .onChange(of: Arrival(updates: updates, live: live && phase == .active && !covered)) { old, new in
                guard old.updates != new.updates else { return }
                settles = .now.addingTimeInterval(OCUpdateMovement.duration + 0.3)
                let shown = shown(), frame = place.frame
                let seen = frame.height > 0 && frame.maxY > shown.lowerBound && frame.minY < shown.upperBound
                movement = seen && old.live && new.live && !reduceMotion
                    ? .init(before: old.updates, opens: frame.minY >= shown.lowerBound - 1) : nil
            }
            .task(id: movement?.id) {
                guard movement != nil else { return }
                do { try await Task.sleep(for: .seconds(OCUpdateMovement.duration + 0.1)) } catch { return }
                movement = nil
            }
            .onGeometryChange(for: Measurement.self) { [id, aliases, handoffCount, newestReply, newestReplyFinished, maskVersion] proxy in
                Measurement(id: id, aliases: aliases, frame: proxy.frame(in: .named(OCOpenedPart.space)), handoffCount: handoffCount,
                            newestReply: newestReply, newestReplyFinished: newestReplyFinished, maskVersion: maskVersion)
            } action: { old, new in
                place.frame = new.frame
                rows.place(row, ids: [new.id] + new.aliases, group: false, new.frame)
                if let id = new.newestReply { measuredReply?(id, new.frame, new.newestReplyFinished) }
                guard old.maskVersion == new.maskVersion, new.handoffCount <= old.handoffCount,
                      old.frame.height > 0, old.frame.height != new.frame.height, old.frame.width == new.frame.width else { return }
                // An update opens at the start of its message. Any other change can be anywhere in it.
                grew(Date.now < settles ? old.frame.minY : old.frame.maxY, new.frame.height - old.frame.height)
            }
            // Something over the whole screen takes the conversation away and brings it back without measuring it again.
            .onAppear { if place.frame.height > 0 { rows.place(row, ids: [id] + aliases, group: false, place.frame) } }
            .onDisappear { rows.remove(row) }
    }
}

/// Reads what it shows in a body of its own, so a change there doesn't redraw everything around it.
struct OCOwnBody<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

extension EnvironmentValues {
    @Entry var ocTranscriptRests = false
}

/// Keeps what it last showed while something covers it. Drawing a long conversation again for every live event
/// behind an open artifact or list held up what was in front. Once uncovered, it shows everything new at once.
struct OCRestsWhileCovered<Content: View>: View {
    let covered: Bool
    let id: String
    @ViewBuilder let content: () -> Content
    @State private var kept = OCKept<Content>()
    var body: some View { kept.value(covered: covered, id: id, make: content) }
}

@MainActor final class OCKept<Value> {
    private var last: (id: String, value: Value)?

    /// Covered, it is made once more, because what it holds has to know that it is out of sight.
    func value(covered: Bool, id: String, make: () -> Value) -> Value {
        guard covered else {
            last = nil
            return make()
        }
        if let last, last.id == id { return last.value }
        let value = make()
        last = (id, value)
        return value
    }
}

@MainActor @Observable
private final class OCTranscriptViewport {
    var revision = 0
    var nearBottom: Bool?
    var departure = OCTranscriptDeparture()
    var atReplyStart = false
    var measuringArrival = false
    var returningToEndAfter: String?
    var hasSuggestionTailPadding = false
}

/// Only the scroll view tracks its position and resize revision. These
/// properties change as the draft wraps, not because message content changed.
private struct OCTranscriptScrollPosition: ViewModifier {
    @Binding var position: ScrollPosition
    let viewport: OCTranscriptViewport
    let layout: OCTranscriptLayout
    let composerKeys: OCReplyTyping
    let following: Bool
    let returnAnchor: UnitPoint?
    let currentY: () -> CGFloat?

    func body(content: Content) -> some View {
        let keysActive = composerKeys.active
        let anchored = following && returnAnchor != .top && (keysActive || returnAnchor == .bottom) &&
            !viewport.atReplyStart && !viewport.measuringArrival
        // This modifier alone watches the typing window. Changing the size
        // policy leaves the transcript at its current position.
        content
            .defaultScrollAnchor(anchored ? .bottom : following && returnAnchor == .top ? .top : nil, for: .sizeChanges)
            .scrollPosition($position)
            .onChange(of: keysActive) { old, new in
                // SwiftUI can keep following its last size anchor even after
                // the policy changes. Pin the same visible point, so the next
                // new line uses the original animated follow instead.
                guard old, !new, returnAnchor == nil, following, !viewport.atReplyStart,
                      !viewport.measuringArrival, let y = currentY() else { return }
                layout.settle(for: .milliseconds(450))
                layout.head(for: y, glides: false)
                withTransaction(Transaction(animation: nil)) { position.scrollTo(y: y) }
            }
    }
}

private struct OCTranscriptViewportActions: ViewModifier {
    let viewport: OCTranscriptViewport
    let nearChanged: (Bool?) -> Void
    let align: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: viewport.nearBottom) { _, near in nearChanged(near) }
            .task(id: viewport.revision) { await align() }
    }
}

@MainActor @Observable
private final class OCFittedComposer {
    var lines = 8
    /// Keep a long quote and attachments from crowding out the draft.
    var extrasLimit: CGFloat?
    /// What went wrong above the draft at larger text sizes.
    var noticesHeight: CGFloat = 0
}

/// Inline requests take precedence over automatic floating UI. Both chats can be visible side by side.
struct OCInlineRequestIDs: PreferenceKey {
    static var defaultValue: Set<String> { [] }
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) { value.formUnion(nextValue()) }
}

struct OCChat: View {
    @Environment(\.ocWindowRoom) private var room
    #if os(iOS)
    @Environment(\.ocWorkbenchKeyboardTarget) private var keyboardTarget
    #endif
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    @Bindable var thread: OCThread
    let showMenu: Bool
    let toggleSidebar: () -> Void
    @Binding var editorFocused: Bool
    var isVisible = true
    /// The keyboard belongs to what is beside this conversation. A tap here puts it away too.
    var neighborTypes = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocCovered) private var chatCovered
    @Environment(\.ocUnderArtifact) private var underArtifact
    @Environment(\.ocWindowCovered) private var windowCovered
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ocSplitWorkbench) private var split
    @Environment(\.ocCompactChatEditing) private var compactEditing
    @Environment(\.openURL) private var openURL
    #if os(macOS)
    @Environment(\.ocMacLasso) private var macLasso
    #endif
    @AppStorage("unbound.appearance") private var appearance = 0
    private var forcedScheme: ColorScheme? { appearance == 0 ? nil : appearance == 2 ? .dark : .light }

    private func showDrive(_ open: OCDriveOpen) {
        messagePanel = .drive(directory: thread.directory, open: open)
    }

    private func openDriveLink(_ url: URL) -> Bool {
        guard let link = OCDriveLink(url) else { return false }
        let drive = OCGoogleDrive(api: workspace.api, directory: thread.directory)
        keepReading()
        guard let id = link.fileID else {
            openURL(url)
            return true
        }
        Task {
            do {
                let info = try await drive.fileInfo(id)
                messagePanel = .drive(directory: thread.directory, open: .init(
                    url: url, name: info.name, fileID: id, info: info, failure: nil))
            } catch let error as OCError where error.driveInlineUnavailable {
                openURL(url)
            } catch {
                messagePanel = .drive(directory: thread.directory, open: .init(
                    url: url, name: nil, fileID: id, info: nil,
                    failure: OCServerSelection.explain(error)))
            }
        }
        return true
    }

    @State private var panel = OCComposerPanel()
    /// Runs once the panel is gone, because two things can't open at the same time.
    @State private var afterPanel: OCComposerPanel.Action?
    @State private var follow = true
    @State private var reading = false
    @State private var foldMotion: OCTranscriptFoldMotion?
    @State private var foldPadding: CGFloat = 0
    /// A deck changes below the tapped line, even when it is the last thing in the chat.
    @State private var suggestionTail: (top: CGFloat, minimum: CGFloat)?
    /// The proposal a tap just opened, so only its own opening moves the page to show it.
    @State private var pendingProposalReveal: String?
    @State private var rejectedFoldParts = Set<String>()
    /// Changes with nearly every scroll and every new line, so nothing on screen may depend on it.
    @State private var layout = OCTranscriptLayout()
    /// Other rows are to be laid out. Which ones is in `layout`.
    @State private var relaid = 0
    @State private var fittedComposer = OCFittedComposer()
    @ScaledMetric(relativeTo: .body) private var messageLine: CGFloat = 22
    @State private var viewport = OCTranscriptViewport()
    // ScrollView writes back during layout. Keep that write out of the observable viewport.
    @State private var position = ScrollPosition()
    @State private var newReply = OCNewReply()
    /// The message an answer points to, outlined for a moment.
    @State private var quoted: OCQuotedTarget?
    @State private var quoteIssue: String?
    @State private var openedPart: OCOpenedPart?
    /// When the newest brief that was on screen here arrived.
    @AppStorage("unbound.brief.shown") private var shownBrief = 0.0
    @State private var expanded = Set<String>()
    @State private var selectingText: String?
    @State private var declinedAccess = Set<String>()
    @State private var fallbacks: [String: OCFallbackChange] = [:]
    @State private var directions: Set<String> = []
    @State private var taskDecisionReads = OCTranscriptDecisionReads()
    @State private var unreadStart: String?
    @State private var announcedBackgroundReply: String?
    @State private var arrivalIdle: Int?
    @State private var waitingForHistory = true
    @State private var leftAfter: String?
    /// After leaving, neither yesterday's rows nor yesterday's metadata settles the divider.
    @State private var revisionsAtLeave: (rows: Int, session: Int)?
    @State private var awaitsReply = false
    @State private var filePicker = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var messagePanel: OCMessagePanel?
    @State private var photoPicker = false
    @State private var headerCoversQuestion = false
    @FocusState private var focused: Bool
    #if os(iOS)
    @AppStorage("unbound.tablet.taskPanel") private var remembersTasks = true
    #endif
    @State private var slowSend = false
    @State private var typesInCard = false
    /// The conversation was following new lines when the owner began to type in a card.
    @State private var followedBeforeCard = false
    /// Waiting cards on screen now. While one is, nothing needs to point at it.
    @State private var cardsInView: Set<String> = []
    @State private var reconnecting = false

    private struct OCDecision: Identifiable {
        let id: String
        let row: OCValue
        let permission: Bool
        let sessionID: String
        /// Set when a worker below this chat is asking.
        var task: String?
        var folder: String?
        /// Set while only this device says that it waits.
        var pending: OCPendingApproval.State?

        var anchor: OCPushRequest.Anchor {
            .init(sessionID: sessionID, requestID: id, kind: permission ? .permission : .form)
        }
    }

    /// Everything that waits for the person here, this chat's own requests first.
    private var decisions: [OCDecision] {
        func own(_ rows: [OCValue], permission: Bool) -> [OCDecision] {
            rows.compactMap { row in
                let owner = row["sessionID"].string == OCServiceQuestion.owner ? OCServiceQuestion.owner : thread.id
                guard permission || workspace.showsMockupQuestion(row, in: owner) else { return nil }
                // A list from before the answer can arrive after it.
                if permission, let id = row["id"].string, workspace.isSettled(owner, id) { return nil }
                return row["id"].string.map { OCDecision(id: $0, row: row, permission: permission, sessionID: owner) }
            }
        }
        var result = own(thread.permissions, permission: true) + own(thread.forms, permission: false)
        result += workspace.answerableTaskDecisions(under: thread.session).compactMap { task, ask in
            guard ask.kind == .permission || workspace.showsMockupQuestion(ask.raw, in: ask.sessionID) else { return nil }
            return OCDecision(id: ask.requestID, row: ask.raw, permission: ask.kind == .permission,
                              sessionID: ask.sessionID, task: task.title, folder: task.session.directory)
        }
        guard !workspace.pendingApprovals.isEmpty, thread.session.archivedAt == nil else { return result }
        result += workspace.pendingApprovals(in: thread.id, except: Set(result.map(\.anchor))).map { approval in
            OCDecision(id: approval.request.requestID, row: approval.raw, permission: true, sessionID: approval.request.sessionID,
                       task: workspace.askerTitle(approval, in: thread.id), pending: approval.state)
        }
        return result
    }

    @ViewBuilder private func decisionCard(_ ask: OCDecision) -> some View {
        let finished = {
            // Opening a card's details stops the conversation where it is. Answering starts it again.
            if layout.paused { latest() }
            workspace.reloadTasks()
            Task { await workspace.synchronize() }
        }
        Group {
            if ask.permission {
                OCPermissionCard(workspace: workspace, sessionID: ask.sessionID, item: ask.row, place: thread.id,
                                 after: thread.timelineRows.last?.id, asking: ask.task, pending: ask.pending,
                                 reading: keepReading, typing: answering, onComplete: finished)
            } else {
                let folder = decisionFolder(ask)
                OCFormCard(client: thread.client, sessionID: ask.sessionID, item: ask.row, asking: ask.task,
                           unsure: ask.sessionID == OCServiceQuestion.owner
                               && workspace.serviceQuestionMayBelongElsewhere(ask.row, in: thread),
                           folder: folder, workspace: workspace,
                           visible: isVisible && !headerCoversQuestion && !panel.open && messagePanel == nil &&
                               !filePicker && !photoPicker && quoteIssue == nil,
                           typing: answering, sent: { sent in
                               guard let sent else { return }
                               let line = OCPlacedDecisions(decisions: sent, sessionID: ask.sessionID, place: thread.id,
                                                            after: thread.timelineRows.last?.id, task: ask.task, folder: folder)
                               workspace.sentDecisions = workspace.sentDecisions.suffix(49) + [line]
                           }, onComplete: finished)
            }
        }
        .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
    }

    private func decisionFolder(_ ask: OCDecision) -> String? {
        ask.folder ?? workspace.sessions.first { $0.id == ask.sessionID }?.directory
            ?? (ask.task == nil ? thread.directory : nil)
    }

    @ViewBuilder private func secretCard(_ request: OCSecretRequest) -> some View {
        if let client = workspace.secretClient {
            OCSecretCard(client: client, request: request, online: workspace.isOnline, typing: answering) {
                Task { await workspace.refreshSecrets() }
            }
            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
        }
    }

    /// Something above the message box waits for the owner, apart from OpenCode's own questions.
    private var privateCards: Bool {
        !workspace.secrets(in: thread.id).isEmpty || !workspace.takeovers(in: thread.id).isEmpty
    }

    private struct Suggested {
        var cards: [OCProactive.Suggestion] = []
        var note: OCPlacedSuggestions.Note?
        var hidden = false
    }

    /// A main chat shows its suggestions in the brief instead.
    private var offersSuggestions: Bool {
        workspace.showsFollowUps && thread.loaded && thread.session.isSidebarRoot && !thread.session.appearance.primary && !replyingToTask
    }

    /// This project's suggestions, by the message on screen that each one arrived after.
    private func placedSuggestions(_ messages: [OCMessage]) -> [OCPlacedSuggestions.Place: Suggested] {
        guard offersSuggestions else { return [:] }
        func spot(_ arrived: Date) -> OCPlacedSuggestions.Place? {
            OCPlacedSuggestions.place(arrived, in: messages, hasEarlier: thread.older != nil)
        }
        var result: [OCPlacedSuggestions.Place: Suggested] = [:]
        for card in workspace.suggestions.cards(in: thread.session) where !workspace.starts.contains(card.childSessionID) {
            if let place = spot(card.arrived) { result[place, default: Suggested()].cards.append(card) }
        }
        if let note = workspace.suggestions.note, note.channelID == thread.id, let place = spot(note.arrived) {
            result[place, default: Suggested()].note = note
        }
        if let card = workspace.proposals.hidden, card.channelID == thread.id, let place = spot(card.arrived) {
            result[place, default: Suggested()].hidden = true
        }
        return result
    }

    @ViewBuilder private func suggestions(_ placed: Suggested?) -> some View {
        if let placed {
            OCPlacedSuggestionsView(workspace: workspace, cards: placed.cards, note: placed.note, showsHidden: placed.hidden,
                                    typing: answering, reading: keepReading,
                                    openProposal: openSuggestionPosition, collapseProposal: collapseSuggestionPosition)
                .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
        }
    }

    private func startedTasks(_ rows: [OCStartedTasks.Row]?, linkedTasks: Set<String>) -> some View {
        ForEach(rows ?? []) { row in
            OCStartedTaskRow(row: row, workspace: workspace, thread: thread, linked: linkedTasks.contains(row.id)) { task in
                keepReading()
                app.releaseReaderChat(in: room)
                workspace.openLinkedTask(task)
            }
            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
        }
    }

    private func brief(empty: Bool) -> some View {
        OCDailyBrief(app: app, workspace: workspace, channel: thread.session, empty: empty,
                     visible: isVisible, typing: answering, reading: keepReading,
                     openProposal: { proposal in
                         openSuggestionPosition(proposal, animation: nil) {
                             workspace.proposals.show(proposal, in: .brief)
                         }
                     }, collapseProposal: { proposal in
                         collapseSuggestionPosition(nil) {
                             workspace.proposals.close(proposal, in: .brief)
                         }
                     })
            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
    }

    private func receiptRows(_ rows: [OCPermissionReceipt]?) -> some View {
        ForEach(rows ?? []) { OCPermissionReceiptRow(workspace: workspace, receipt: $0) }
    }

    private func placedDecisions(_ messages: [OCMessage]) -> [String?: [OCPlacedDecisions]] {
        OCPlacedDecisions.placed(workspace.sentDecisions, chat: thread.id, rows: thread.timelineRows,
                                 shown: Set(messages.map(\.id)), inbox: queuedPrompts)
    }

    private func decisionLines(_ lines: [OCPlacedDecisions]?) -> some View {
        ForEach(lines ?? [], id: \.rowKey) { line in
            OCSentDecisionsRow(workspace: workspace, line: line, thread: thread, reading: keepReading, typing: answering)
                .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
        }
    }

    private var queuedPrompts: [OCQueuedPrompt] {
        let removed = thread.messageDeletions.removedIDs
        return thread.transcriptInbox.filter { !removed.contains($0.id) }
    }
    private var dictating: Bool { thread.dictation.busy }
    private var importing: Bool { thread.importing }
    private var canUseComposer: Bool {
        OCReadPresentation.composerReachable(visible: isVisible, underArtifact: underArtifact)
    }
    private var canSubmit: Bool {
        canUseComposer && (thread.canSend || dictating && thread.dictation.canSend && !thread.waitingForTranscript(in: thread.composer))
            && !importing && !thread.dictation.sending && !thread.dictation.control.stopAfterCapture
    }

    private func answering(_ typing: Bool) {
        editorFocused = typing
        layout.settle(for: .milliseconds(350))
        if typing {
            suggestionTail = nil
            refreshSuggestionTailPadding()
        }
        #if os(iOS)
        guard typesInCard != typing else { return }
        typesInCard = typing
        // What was opened before says nothing about where this field is.
        openedPart = nil
        layout.settling?.cancel()
        if typing {
            // Following the end would push the card's field up under the header when the keyboard comes.
            followedBeforeCard = follow || layout.tap != nil
            keepReading()
        } else if followedBeforeCard {
            followedBeforeCard = false
            latest()
        }
        #endif
    }

    private func keepSuggestionPosition(_ animation: Animation?, change: () -> Void) {
        guard let current = layout.current, current.viewport > 0 else { change(); return }
        let top = max(0, layout.top)
        layout.stopTap()
        layout.card = nil
        layout.resizingQuestion = nil
        layout.paused = false
        follow = false
        #if os(iOS)
        followedBeforeCard = false
        #endif
        // A row below the deck may move during this layout. Don't let the old
        // reading-line anchor follow it away from the header.
        layout.line = nil
        layout.placed = true
        layout.head(for: top, glides: false)
        var transaction = Transaction(animation: animation)
        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        withTransaction(transaction) {
            suggestionTail = (top, OCSuggestionPaging.minimumContentHeight(top: top, viewport: current.viewport))
            refreshSuggestionTailPadding()
            position.scrollTo(y: top)
            change()
        }
    }

    /// The reservation below a collapsed card is taller than the conversation, so part of the viewport is blank.
    private var hasSuggestionTailPadding: Bool { viewport.hasSuggestionTailPadding }

    private func refreshSuggestionTailPadding() {
        let padded: Bool
        if let tail = suggestionTail, let page = layout.foldPage {
            padded = tail.minimum > page.size.height + 1
        } else {
            padded = false
        }
        if viewport.hasSuggestionTailPadding != padded { viewport.hasSuggestionTailPadding = padded }
    }

    /// A tap is about to change something here, so the conversation stops following its end.
    private func keepReading() {
        suggestionTail = nil
        refreshSuggestionTailPadding()
        layout.card = nil
        layout.resizingQuestion = nil
        layout.tapped = .now.advanced(by: .milliseconds(500))
        let pauses = follow || layout.tap != nil
        layout.stopTap()
        if follow {
            let unpadded = foldMotion == nil ? nil : layout.foldPage?.size.height
            // A bottom-edge position continues to track the growing bubble even
            // when no scroll was requested. Fix it at the pre-expansion offset.
            if !reading, let current = layout.current, let y = current.readingOffset ?? current.tailOffset {
                let y = min(y, current.followingOffset(newestReply: nil, contentHeight: unpadded))
                scroll(to: y)
            }
            layout.paused = true
            // In the newest reply, its first line or the one being read is the place to come back to.
            if !viewport.atReplyStart { thread.readingPlace = nil }
            stay(chosen: false)
        } else if layout.line == nil {
            stay()
        }
        if pauses { layout.tap = Task { await followAfterTap() } }
        follow = false
        endFoldMotion()
    }

    /// Words are being selected, or an emoji picked for them. They have to stay where they are.
    private var choosesInMessage: Bool { selectingText != nil || layout.parts.choosing }

    /// A tap that opened nothing here leaves the reader at the end, so new messages keep coming into view.
    private func followAfterTap() async {
        repeat {
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
        } while reading || choosesInMessage
        layout.tap = nil
        guard layout.paused, !follow, !typesInCard, layout.card == nil else { return }
        leaveLine()
        follow = true
        viewport.revision &+= 1
    }

    /// Reads on at the line that is at the top edge now. `chosen` makes it the place to come back to,
    /// which a pause at the end isn't.
    private func stay(at top: CGFloat? = nil, chosen: Bool = true) {
        guard let current = layout.current, current.viewport > 0 else { return }
        layout.placed = true
        if layout.part.searches { endSearch() }
        layout.line = layout.rows.line(at: top ?? layout.heading, viewport: current.viewport, width: current.width)
        if chosen {
            thread.readingPlace = layout.line
            if layout.line != nil { thread.transcriptEndMessage = nil }
        }
    }

    /// The reader is at the end, and nothing holds an earlier line. False when the end had to be laid out first.
    @discardableResult
    private func leaveLine() -> Bool {
        layout.stopTap()
        suggestionTail = nil
        refreshSuggestionTailPadding()
        layout.line = nil
        layout.placed = true
        layout.paused = false
        thread.readingPlace = nil
        if layout.part.searches { endSearch() }
        guard layout.part.hidesBelow else { return true }
        lay(.init(end: true))
        layout.settle(for: .milliseconds(450))
        withTransaction(Transaction(animation: nil)) { position.scrollTo(edge: .bottom) }
        return false
    }

    private func lay(_ span: OCTranscriptSpan?) {
        layout.room?.cancel()
        layout.room = nil
        layout.span = span
        relaid &+= 1
    }

    /// The end that is shown while a place is looked for stays.
    private func endSearch() {
        layout.span = OCTranscriptSpan.pinned(layout.part.range, in: layout.items).span
        layout.part.searches = false
    }

    /// The reader has begun something here, so a place that wasn't found yet must not take them away from it.
    private func dropPlace() {
        thread.keepCurrentTranscriptPosition()
        guard !layout.placed, thread.readingPlace != nil, !layout.part.hidesBelow else { return }
        layout.placed = true
        thread.readingPlace = nil
        if layout.part.searches { endSearch() }
    }

    /// The conversation can go to that place now: its message is here, or what comes after it is and that message is gone.
    private func canReturn(to place: OCReadingPlace) -> Bool {
        guard !layout.searched, let message = place.message else { return true }
        if thread.timelineRows.contains(where: { $0.id == message }) { return true }
        let rows = thread.contiguousHistory, others = Set(place.messages)
        guard let next = rows.firstIndex(where: { others.contains($0.id) }) else { return false }
        return next > 0 || thread.older == nil && thread.loaded
    }

    /// What to lay out first in a conversation that was left further up.
    private var returning: OCTranscriptSpan? {
        guard !layout.placed, let place = thread.readingPlace, let message = place.message else { return nil }
        return .init(place: canReturn(to: place) ? place.messages : [message])
    }

    /// Whoever scrolls on finds the next rows there already. Below, they move nothing.
    private func makeRoom() {
        // Behind something else the conversation takes no new rows, so this would never be done.
        guard layout.room == nil, needsRoom, !transcriptRests else { return }
        layout.room = Task {
            while needsRoom {
                // While the page rests, there is time for a letter in between.
                for _ in 0..<4 where needsRoom && hasRoom(2) {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                // Cancelling doesn't stop a wait that is just over. By now the end can be laid out instead of these rows.
                guard !Task.isCancelled else { return }
                guard needsRoom else { break }
                let part = layout.part
                let end = OCTranscriptSpan.reach(1_200, down: layout.items, from: part.range.upperBound)
                layout.span = OCTranscriptSpan.pinned(part.range.lowerBound..<end, in: layout.items).span
                relaid &+= 1
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            layout.room = nil
        }
    }

    /// Adding rows holds the page up for a moment. So most of it happens while it rests, enough for the next swipe,
    /// and in the middle of a swipe only when the end of what is there gets close.
    private var needsRoom: Bool { !hasRoom(reading ? 2 : 8) }

    private func hasRoom(_ screens: CGFloat) -> Bool {
        guard layout.part.hidesBelow, let current = layout.current, current.viewport > 0 else { return true }
        return current.content - layout.top >= screens * current.viewport
    }

    private func layOutEarlier() {
        let part = layout.part
        let start = OCTranscriptSpan.reach(OCTranscriptSpan.opening, up: layout.items, from: part.range.lowerBound)
        layout.span = OCTranscriptSpan.pinned(start..<part.range.upperBound, in: layout.items).span
        relaid &+= 1
    }

    private func scroll(to y: CGFloat, animation: Animation? = nil) {
        if let tail = suggestionTail, abs(tail.top - y) > 1 {
            suggestionTail = nil
            refreshSuggestionTailPadding()
        }
        layout.head(for: y, glides: animation != nil)
        withTransaction(Transaction(animation: animation)) { position.scrollTo(y: y) }
    }

    /// SwiftUI repeats the last glide it was asked for when the page then moves without a finger, as with a scroll bar
    /// or a key, and takes the reader back. So ask for the same place once more, without a glide.
    private func endGlide() {
        guard let y = position.y, abs(y - layout.top) <= 1 else { return }
        withTransaction(Transaction(animation: nil)) { position.scrollTo(y: y) }
    }

    /// Something changed its height or place, so the line that is being read goes back to where it was. Never call
    /// this for a scroll alone: the line decides where the page is then, not the other way around.
    private func keepLine() {
        guard !reading, layout.jumping <= .now, let current = layout.current, current.viewport > 0 else { return }
        if follow {
            // A conversation opens where its reader left it, as soon as that is here.
            guard !layout.placed, let place = thread.readingPlace, let row = place.row,
                  layout.rows.holds(row) || canReturn(to: place),
                  layout.rows.top(of: place, viewport: current.viewport, width: current.width) != nil else { return }
            clearReplyLead()
            layout.placed = true
            layout.line = place
            follow = false
        }
        guard let line = layout.line, let top = layout.rows.top(of: line, viewport: current.viewport, width: current.width) else { return }
        let target = max(0, min(top, current.content - current.viewport))
        guard abs(target - layout.heading) > 1 else { return }
        scroll(to: target, animation: layout.glides ? .smooth(duration: 0.3) : nil)
        // What was kept below the old place isn't needed below this one.
        if !follow, unpaddedHeight != nil { relaid &+= 1 }
    }

    /// A message above the screen got taller. Move along with it, so the end doesn't glide.
    private func keepEnd(_ place: CGFloat, _ growth: CGFloat) {
        // The scroll view itself goes back to the end of a page that got shorter.
        // The first line of a long reply is kept by its own measurement.
        guard growth > 0, follow, !reading, isVisible, foldMotion == nil, !viewport.atReplyStart, place < layout.top else { return }
        scroll(to: max(0, layout.heading + growth), animation: layout.glides ? .smooth(duration: 0.28) : nil)
    }

    /// Brings in earlier messages and keeps what is being read in place.
    /// Someone who asked for them also gets to see the end of what came in.
    private func loadEarlier(asked: Bool, filling: Bool = false) async {
        let hidden = layout.part.hidesAbove
        guard hidden || thread.older != nil else { return }
        if asked, follow {
            stay()
            follow = false
        }
        var start: CGFloat?
        let pages = asked ? OCThread.maxEarlierPages : (filling ? OCThread.openingFillPages : OCThread.unaskedPages)
        let mode: OCThread.EarlierRead = filling ? .opening(needsEarlierRoom) : .requested
        if hidden {
            start = layout.top
            layOutEarlier()
        } else {
            await thread.loadOlder(pages: pages, mode: mode) {
                // Moving the conversation would stop a swipe, so wait for it to come to rest.
                let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(3))
                while reading, clock.now < limit, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                if start == nil { start = layout.top }
            }
        }
        let line = layout.line
        // Text can take a few passes to reach its height.
        try? await Task.sleep(for: .milliseconds(300))
        // Filling a gap can insert below the reader instead of above.
        guard asked, let start, !follow, !reading, layout.line == line, let current = layout.current, layout.top - start > 1 else { return }
        let target = max(0, layout.top - current.viewport / 3)
        stay(at: target)
        scroll(to: target, animation: reduceMotion ? nil : .smooth(duration: 0.3))
    }

    /// The place to come back to can be further up than what was kept on this device.
    private func findPlace() async {
        guard !layout.placed, let place = thread.readingPlace, let message = place.message else { return }
        for _ in 0..<OCThread.openingFillPages {
            guard !layout.placed, !canReturn(to: place),
                  !thread.messageDeletions.removedIDs.contains(message),
                  let older = thread.older else { break }
            await thread.loadOlder(pages: OCThread.unaskedPages)
            guard !Task.isCancelled else { return }
            if thread.older == older { break }
        }
        guard !layout.placed else { return }
        layout.searched = true
        relaid &+= 1
        keepLine()
        // The rows around it are laid out first.
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, !layout.placed else { return }
        keepLine()
        if layout.part.hidesBelow { latest() } else { dropPlace() }
    }

    private func needsEarlierRoom() -> Bool {
        guard isVisible, phase == .active, !layout.part.hidesAbove else { return false }
        guard let current = layout.current, current.viewport > 0 else { return true }
        var start: CGFloat = 0
        if let gap = thread.historyGaps.last {
            guard let mark = layout.gapFrame, mark.id == gap.id else { return true }
            start = mark.bottom
        }
        let newest = layout.leadingBounds?.minY ?? (current.content - current.viewport)
        return newest - start < 3 * current.viewport
    }

    /// Has earlier messages ready before the reader gets to the top.
    private func loadEarlierNearTop() {
        if layout.part.hidesAbove {
            guard isVisible, phase == .active, !reading, let current = layout.current, layout.top < 4 * current.viewport else { return }
            // Enough for a hard flick. While the page glides, rows above it can't be added without stopping it.
            return layOutEarlier()
        }
        guard isVisible, phase == .active, thread.loaded, thread.connected, !reading, !thread.paging, thread.older != nil,
              let current = layout.current, current.viewport > 0, layout.top < current.viewport else { return }
        Task { await loadEarlier(asked: false) }
    }

    /// Keeps what was just opened in view, starting at its first line.
    private func show(_ part: OCOpenedPart) {
        guard isVisible, !reading, let current = layout.current, current.viewport > 0 else { return }
        guard part.open else {
            // Folding the last thing leaves the reader at the end, so new replies keep coming into view.
            if !part.byItself, !current.clipped { latest() }
            return
        }
        let top = layout.heading
        if !part.byItself {
            layout.stopTap()
            // What was opened at the end is being read now.
            if part.card == nil, !part.stays, !follow { thread.readingPlace = layout.line }
        }
        let place: CGFloat?
        if let card = part.card {
            if case let .arrived(id) = card {
                guard !focused, !typesInCard, !dictating, !layout.seenCards.contains(id), !part.fits(current.viewport),
                      followsEnd || layout.card == id else { return }
                layout.card = id
                if follow {
                    layout.paused = true
                    thread.readingPlace = nil
                    stay(chosen: false)
                    follow = false
                }
            }
            place = part.cardOffset(top: top, viewport: current.viewport)
        } else if part.byItself {
            // At the end, the conversation follows anything that fits.
            guard followsEnd, let arrived = OCDailyBrief.arrived(in: workspace) else { return }
            let pulls = part.mayPull(content: current.content, viewport: current.viewport, arrived: arrived,
                                     shown: Date(timeIntervalSinceReferenceDate: shownBrief))
            shownBrief = max(shownBrief, arrived.timeIntervalSinceReferenceDate)
            guard pulls else { return }
            follow = false
            place = max(0, part.minY - OCOpenedPart.margin)
        } else {
            guard part.wasInView(top: top, viewport: current.viewport) else { return }
            place = part.offset(top: top, viewport: current.viewport)
        }
        guard let place else { return }
        // A card shows itself. The reader's own place stays what it was.
        stay(at: place, chosen: part.card == nil && !part.stays && !part.byItself)
        scroll(to: place, animation: reduceMotion ? nil : .smooth(duration: 0.3))
    }

    /// Opens a proposal where it was offered and remembers to reveal it once.
    private func openSuggestionPosition(_ proposal: OCProposedTask, animation: Animation?, change: () -> Void) {
        pendingProposalReveal = proposal.id
        keepSuggestionPosition(animation, change: change)
    }

    /// Collapses the open proposal without the page moving, and cancels any reveal still pending.
    private func collapseSuggestionPosition(_ animation: Animation?, change: () -> Void) {
        pendingProposalReveal = nil
        keepSuggestionPosition(animation, change: change)
    }

    /// Moves the page just enough to show a suggestion card that a tap just opened, never past its heading.
    private func revealProposal(_ id: String, frame: CGRect) {
        guard pendingProposalReveal == id else { return }
        pendingProposalReveal = nil
        guard isVisible, !reading, let current = layout.current, current.viewport > 0 else { return }
        let top = layout.heading
        let part = OCOpenedPart(open: true, byItself: false, minY: frame.minY, maxY: frame.maxY)
        guard let place = part.offset(top: top, viewport: current.viewport) else {
            suggestionTail = nil
            refreshSuggestionTailPadding()
            return
        }
        layout.stopTap()
        if !follow { thread.readingPlace = layout.line }
        stay(at: place)
        scroll(to: place, animation: reduceMotion ? nil : .smooth(duration: 0.3))
    }

    /// Turning the device moves the keyboard and the card at once, and the card can report its place before the keyboard's.
    private func showCardAgain() {
        layout.settling?.cancel()
        layout.settling = Task {
            guard (try? await Task.sleep(for: .milliseconds(350))) != nil,
                  typesInCard, var part = openedPart, part.stays, part.open else { return }
            part.was = nil
            show(part)
        }
    }

    private func resizedQuestionOffset(_ id: String, in current: OCTranscriptPosition) -> CGFloat? {
        guard let frame = layout.questionFrames[id], frame.height > 0 else { return nil }
        // The new end may be above the question's first line. Use the same
        // placement as a tall question when it first arrives.
        let end = current.followingOffset(newestReply: layout.leadingBounds)
        let top = thread.readingPlace.flatMap { layout.rows.top(of: $0, viewport: current.viewport, width: current.width) }
            ?? (follow || layout.card == id ? end : layout.top)
        let question = OCOpenedPart(open: true, byItself: true, minY: frame.minY, maxY: frame.maxY)
        return question.cardOffset(top: top, viewport: current.viewport)
    }

    private func questionBeingRead(in previous: OCTranscriptPosition) -> String? {
        let oldTop = previous.readingOffset ?? layout.top
        return decisions.first(where: { ask in
            guard !ask.permission else { return false }
            if ask.id == layout.card { return true }
            // After someone scrolls down within a tall card, rotating must not
            // take them back to a heading they'd already scrolled past.
            guard cardsInView.contains(ask.id), let first = layout.questionFrames[ask.id]?.minY else { return false }
            return first >= oldTop - OCOpenedPart.margin && first < oldTop + previous.viewport
        })?.id
    }

    /// The page down to the bottom of the screen of someone who isn't at the end, never more than there is now.
    private var readingRoom: CGSize {
        guard !follow, layout.tapped <= .now, suggestionTail == nil, !layout.part.hidesBelow,
              let current = layout.current, current.viewport > 0, let page = layout.foldPage else { return .zero }
        return .init(width: page.size.width, height: min(current.content, max(0, layout.heading) + current.viewport + 1))
    }

    /// The height of what is really there, while the page is kept taller than that.
    private var unpaddedHeight: CGFloat? {
        guard let page = layout.foldPage else { return nil }
        return suggestionTail != nil || layout.current.map { $0.content > page.size.height + 1 } == true ? page.size.height : nil
    }

    /// Goes to the newest message from anywhere, also while the conversation still coasts from a swipe.
    private func returnToLatest() {
        thread.keepCurrentTranscriptPosition()
        layout.quoteLookup?.cancel()
        layout.resizingQuestion = nil
        let realContent = unpaddedHeight
        let ready = leaveLine()
        let animate = !reduceMotion && !reading && layout.current?.isAway == false
        reading = false
        follow = true
        clearReplyLead()
        if !ready {
            viewport.revision &+= 1
        } else if let current = layout.current {
            scroll(to: current.followingOffset(newestReply: nil, contentHeight: realContent),
                   animation: animate ? .smooth(duration: 0.3) : nil)
        } else {
            layout.settle(for: .milliseconds(450))
            withTransaction(Transaction(animation: animate ? .smooth(duration: 0.3) : nil)) { position.scrollTo(edge: .bottom) }
        }
    }

    private func latest() {
        layout.resizingQuestion = nil
        leaveLine()
        follow = true
        clearReplyLead()
        viewport.revision &+= 1
    }

    private func clearReplyLead() {
        layout.leadingReply = nil
        layout.freshArrival = false
        layout.arrivalMotionUntil = nil
        if viewport.atReplyStart { viewport.atReplyStart = false }
        if viewport.measuringArrival { viewport.measuringArrival = false }
    }

    private var watchesHandoffFolds: Bool {
        follow && !reading && !viewport.atReplyStart && !reduceMotion && phase == .active &&
            thread.loaded && thread.connected && !thread.paging && !underArtifact && transcriptExposed
    }

    private func measureFoldPage(_ page: OCTranscriptFoldPage) {
        let before = layout.foldPage
        layout.foldPage = page
        if let tail = suggestionTail, page.size.height >= tail.minimum - 1 {
            suggestionTail = nil
        }
        refreshSuggestionTailPadding()
        if let tail = suggestionTail, let current = layout.current,
           let fallback = OCSuggestionPaging.visibleFallback(top: min(tail.top, layout.top), content: page.size.height,
                                                             viewport: current.viewport) {
            suggestionTail = nil
            refreshSuggestionTailPadding()
            stay(at: fallback, chosen: false)
            scroll(to: fallback)
        }
        if page.finishedReply { retireCompletedReplyLeadAtEnd() }
        if let motion = foldMotion {
            if !page.watches || page.latest != motion.latest || page.size.width != motion.width { endFoldMotion() }
            return
        }
        guard !page.folds.isEmpty, page.watches, let before, let latest = page.latest else { return }
        let padding = OCTranscriptFoldTail.padding(before: before.size, after: page.size)
        guard padding > 1 else {
            // Reflow or concurrent growth can disprove the speculative floor. Release it explicitly.
            rejectedFoldParts = page.folds
            return
        }
        // Trade the provisional layout floor for an equal amount of space below the last row.
        withTransaction(Transaction(animation: nil)) {
            foldPadding = padding
            foldMotion = .init(latest: latest, width: page.size.width)
        }
    }

    private func easeFoldMotion() async {
        guard let motion = foldMotion else { return }
        // Let the spacer take over the reserved range before animating its height.
        do { try await Task.sleep(for: .milliseconds(34)) } catch { return }
        guard foldMotion?.id == motion.id, watchesHandoffFolds else { return }
        if placeFoldAtReplyStart() { return }
        withAnimation(.smooth(duration: OCTranscriptFoldMotion.duration)) { foldPadding = 0 }
        do { try await Task.sleep(for: .milliseconds(460)) } catch { return }
        if foldMotion?.id == motion.id { endFoldMotion() }
    }

    @discardableResult
    private func placeFoldAtReplyStart() -> Bool {
        guard let motion = foldMotion, watchesHandoffFolds, let current = layout.current, current.viewport > 0,
              let height = layout.foldPage?.size.height,
              let reply = layout.newestReplyFrame, reply.id == motion.latest else { return false }
        let end = current.followingOffset(newestReply: nil, contentHeight: height)
        let target = current.followingOffset(newestReply: reply.bounds, contentHeight: height)
        guard target < end - 1 else { return false }
        // A long reply, or a fitting reply with cards below, must keep its first line visible.
        endFoldMotion(at: target)
        return true
    }

    private func endFoldMotion(at target: CGFloat? = nil) {
        guard foldMotion != nil else { return }
        withTransaction(Transaction(animation: nil)) {
            if let target { scroll(to: target) }
            // The native scroll view clamps only if the interrupted offset is outside the real range.
            foldPadding = 0
            foldMotion = nil
        }
        if follow, !reading, isVisible { viewport.revision &+= 1 }
    }

    private func received(_ after: OCTranscriptArrival) {
        let finishedSameReply = !after.unfinished && layout.visibleEnd?.unfinished == true && layout.visibleEnd?.id == after.id
        layout.visibleEnd = after
        let removed = thread.messageDeletions.removedIDs
        if let lead = layout.leadingReply, removed.contains(lead) { clearReplyLead() }
        if let pin = viewport.returningToEndAfter, removed.contains(pin) { clearReturnAnchor() }
        if let saved = thread.transcriptEndMessage {
            let firstRead = after.loaded && layout.arrival.latestID == nil
            let missingFromFirstRead = firstRead &&
                !thread.transcriptRows.contains(where: { $0.id == saved })
            if removed.contains(saved) || missingFromFirstRead {
                thread.transcriptEndMessage = nil
                if viewport.returningToEndAfter == saved { clearReturnAnchor() }
            } else if firstRead, viewport.returningToEndAfter == nil {
                // The disk copy may have arrived after onAppear.
                viewport.returningToEndAfter = saved
            }
        }
        guard let before = layout.arrival.receive(after, in: thread.transcriptRows, removed: removed,
                                                  savedEnd: thread.transcriptEndMessage),
              let id = after.id else {
            if finishedSameReply {
                if waitingForHistory, follow, !reading, phase == .active, isVisible, revisionsAtLeave == nil,
                   !workspace.isAwaitingSessionRefresh(thread.id) {
                    waitingForHistory = false
                    unreadStart = nil
                }
                rememberTranscriptEnd()
                retireCompletedReplyLeadAtEnd()
            }
            return
        }
        if let motion = foldMotion, motion.latest != id { endFoldMotion() }
        if viewport.returningToEndAfter != nil, let offset = layout.returningEndOffset {
            // Give a new reply the existing numeric-position/first-line path,
            // rather than letting the return edge follow its growing bottom.
            scroll(to: offset)
        }
        clearReturnAnchor()
        // Whoever watches from the first line of a long reply is reading it. Only the very bottom goes along.
        if before.active, after.active { keepReplyStart() }
        clearReplyLead()
        if after.reply {
            layout.leadingReply = id
            if follow, !reading, after.active, thread.composerKeys.active { viewport.measuringArrival = true }
        }
        layout.freshArrival = before.active && after.active
        if follow, !reading, after.active { viewport.revision &+= 1 }
    }

    private func rememberTranscriptEnd() {
        guard transcriptExposed, phase == .active, layout.placed || thread.readingPlace == nil,
              thread.loaded, follow, !reading, !viewport.atReplyStart, let current = layout.current, !current.clipped,
              let end = layout.visibleEnd, !end.unfinished, let id = end.id,
              !thread.messageDeletions.removedIDs.contains(id) else { return }
        thread.readingPlace = nil
        thread.transcriptEndMessage = id
        retireCompletedReplyLeadAtEnd()
    }

    private func retireCompletedReplyLeadAtEnd() {
        // Once the whole completed reply has been seen at the real end, later
        // reactions or status rows must not bring back its first-line limit.
        guard let id = layout.leadingReply, thread.loaded, follow, !reading, !viewport.atReplyStart,
              isVisible, phase == .active, foldMotion == nil,
              let end = layout.visibleEnd, end.id == id, !end.unfinished,
              !thread.messageDeletions.removedIDs.contains(id),
              let reply = layout.newestReplyFrame, reply.id == id, reply.finished,
              let page = layout.foldPage, page.latest == id, page.finishedReply, page.folds.isEmpty,
              let current = layout.current, let tail = current.confirmedTail(contentHeight: page.size.height),
              current.followingOffset(newestReply: reply.bounds) >= tail - 1,
              reply.bounds.maxY <= tail + current.viewport + 1 else { return }
        clearReplyLead()
    }

    private func clearReturnAnchor() {
        viewport.returningToEndAfter = nil
        layout.returningEndOffset = nil
    }

    private func leaveTranscript() {
        let dragged = reading && layout.draggedTranscript
        let reachedEnd = dragged && layout.current?.clipped == false
        // Clipping can be a pending glide, and a resting finger is not a drag.
        let keepsFollowing = reachedEnd || (follow && !dragged && !viewport.atReplyStart)
        if reachedEnd {
            leaveLine()
            follow = true
        }
        let end = layout.visibleEnd
        if keepsFollowing, let end, !end.unfinished, let id = end.id {
            viewport.returningToEndAfter = id
            layout.returningEndOffset = layout.top
            if thread.loaded { thread.transcriptEndMessage = id }
            clearReplyLead()
            withTransaction(Transaction(animation: nil)) { position.scrollTo(edge: .bottom) }
        } else {
            clearReturnAnchor()
            if end?.unfinished == true {
                thread.transcriptEndMessage = nil
                // This same reply may grow while away without becoming a new arrival.
                if keepsFollowing, layout.leadingReply != end?.id {
                    clearReplyLead()
                    layout.leadingReply = end?.id
                }
            }
            if dragged, let swipe = layout.followingSwipe, let position = layout.current, position.clipped {
                let offset = min(max(0, layout.top), position.followingOffset(newestReply: nil))
                if swipe.offset - offset > OCTranscriptPosition.tailTouchSlop {
                    follow = false
                    thread.transcriptEndMessage = nil
                } else if swipe.reply != nil, offset - swipe.offset > OCTranscriptPosition.tailTouchSlop {
                    follow = false
                }
            }
        }
        reading = false
        layout.followingSwipe = nil
        layout.reachedTail = nil
        layout.draggedTranscript = false
        // The swipe ends here, wherever it got to.
        if !follow {
            if dragged || layout.line == nil { stay() }
            clearReplyLead()
        }
    }

    /// The conversation rests at the first line of a long reply. That line stays, like any other that is being read.
    private func keepReplyStart() {
        guard viewport.atReplyStart, follow || layout.tap != nil else { return }
        layout.stopTap()
        layout.paused = false
        stay()
        follow = false
    }

    /// The very bottom, and not the first line of a long reply with more below it.
    private var followsEnd: Bool { follow && !viewport.atReplyStart }

    /// A swipe by the reader came to rest. Only at the very bottom does the conversation go on with the agent.
    /// Anywhere else the line that is being read stays, also partway through the newest reply.
    private func swiped(to offset: CGFloat, atTail: Bool) {
        let start = layout.followingSwipe?.offset ?? layout.swipeStart ?? offset
        // A finger that only rested while the end moved on hasn't left it. The first line of a long reply isn't the end.
        let rested = follow && abs(offset - start) <= (viewport.atReplyStart ? 0.5 : OCTranscriptPosition.tailTouchSlop)
        // A bounce at the end doesn't count as returning to it, so a reply that is still short keeps its first-line limit.
        let returned = atTail && (!follow || offset - start > OCTranscriptPosition.tailTouchSlop)
        if atTail || rested {
            leaveLine()
            follow = true
            if returned { clearReplyLead() }
        } else {
            stay(at: offset)
            follow = false
            clearReplyLead()
        }
    }

    private func measuredNewestReply(_ id: String, _ bounds: CGRect, _ finished: Bool) {
        guard bounds.height > 0 else { return }
        let before = layout.leadingBounds, turning = .now < layout.turning
        layout.newestReplyFrame = (id, bounds, finished)
        layout.awaitsReply = false
        if foldMotion != nil, placeFoldAtReplyStart() { return }
        guard id == layout.leadingReply, follow, !reading, isVisible, let current = layout.current else { return }
        // Completion can change without changing the row's size. Either this
        // measurement or the visible arrival can be delivered first.
        if finished {
            retireCompletedReplyLeadAtEnd()
            guard layout.leadingReply == id else { return }
        }
        // Something above a long reply that shows from its first line. That line stays on the screen without a glide.
        // While the page takes another width, it is aligned below, in one move. A second one in the same frame can get lost.
        if let before, viewport.atReplyStart, !turning, foldMotion == nil, !layout.glides,
           abs(bounds.minY - before.minY) > 1 {
            scroll(to: max(0, layout.heading + bounds.minY - before.minY))
        }
        // A fold above a reply can move its first line even when the total content height doesn't change.
        if turning || before == nil || abs(current.followingOffset(newestReply: before) - current.followingOffset(newestReply: bounds)) > 1 {
            if turning { align(atOnce: true) }
            viewport.revision &+= 1
        }
    }

    var body: some View {
        let inlineRequests = Set(decisions.map(\.id) + workspace.secrets(in: thread.id).map(\.id)
                                 + workspace.takeovers(in: thread.id).map(\.id))
        // Takes exactly the room there is. A message that is too tall for a moment can't stretch the screen around it.
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.height = $0; fitMessage() }
            .overlay(alignment: .bottom) { filledScreen(hidesFloatingStatus: !inlineRequests.isEmpty) }
            .ocWatchBounds(.chat, in: thread.id, when: transcriptExposed, decisionPending: !decisions.isEmpty)
            .preference(key: OCInlineRequestIDs.self, value: transcriptExposed ? inlineRequests : [])
    }

    private var transcriptExposed: Bool {
        OCReadPresentation.transcriptExposed(visible: isVisible,
            covered: chatCovered || windowCovered || app.coversChat(in: room) || messagePanel != nil)
    }

    private var transcriptRests: Bool {
        OCReadPresentation.transcriptRests(visible: isVisible, underArtifact: underArtifact, active: phase == .active, paging: thread.paging)
    }

    private func restingTranscript(hidesFloatingStatus: Bool) -> some View {
        let covered = transcriptRests
        return OCRestsWhileCovered(covered: covered, id: thread.id) { transcript(hidesFloatingStatus: hidesFloatingStatus) }
            .environment(\.ocTranscriptRests, covered)
            .onChange(of: covered) { _, covered in
                layout.room?.cancel()
                layout.room = nil
                if !covered { makeRoom() }
            }
            // These notice what happens at the time, also while the conversation is covered.
            .onChange(of: thread.transcriptChildren.map(\.id)) { _, _ in workspace.starts.note(thread.transcriptChildren) }
            .onChange(of: workspace.starts.all.last { $0.parentID == thread.id }?.id) { _, id in
                // Like a message just sent, a task just started is what the owner wants to see.
                if id != nil, isVisible { latest() }
            }
            .onChange(of: openedPart) { _, part in if let part { show(part) } }
            .onChange(of: app.latestRequests) { _, _ in if isVisible { returnToLatest() } }
    }

    private func chatCanvas(hidesFloatingStatus: Bool) -> some View {
        let canvas = restingTranscript(hidesFloatingStatus: hidesFloatingStatus)
            .environment(\.ocReactionTranscriptExposed, transcriptExposed)
            .environment(\.ocReplyPlace, OCReplyPlace(api: workspace.api, directory: thread.directory,
                                                       made: OCMadeMedia.paths(in: thread.timelineRows),
                                                       alreadyShown: OCMadeMedia.alreadyShown(in: thread.timelineRows, directory: thread.directory),
                                                       open: open, play: { messagePanel = .media($0) }))
            .background(palette.background)
            .safeAreaInset(edge: .bottom, spacing:0) {
                // The keyboard leaves little room, and an answer goes in the card, not here.
                if !typesInCard {
                    // Typing changes the draft with every letter, and only the message box may redraw for that.
                    OCOwnBody { composer }.allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.composer = $0; fitMessage() }
                        .ocWatchBounds(.composer, in: thread.id, when: isVisible)
                } else if speaking || dictationOffComposer, isVisible {
                    // Without the message box, live voice or dictation still needs its controls.
                    microphoneBar(chat: nil).padding(.horizontal, 16).padding(.vertical, 7).frame(maxWidth: 760)
                        .ocWatchBounds(.composer, in: thread.id)
                }
            }
        #if os(iOS)
        return canvas.modifier(OCChatSwipes(
            enabled: transcriptExposed && phase == .active && selectingText == nil,
            canOpenTasks: app.canReturnToTasks(in: room) || !app.showsTasks(in: room),
            openTasks: { openTasksBySwipe() },
            focusReply: { if canUseComposer && !typesInCard { focused = true } }
        ))
        #else
        return canvas
        #endif
    }

    private func filledScreen(hidesFloatingStatus: Bool) -> some View {
        chatCanvas(hidesFloatingStatus: hidesFloatingStatus)
            // Keep the header and its floating working pill outside the transcript's pan.
            .modifier(OCChatTopBar(app: app, thread: thread, showMenu: showMenu,
                                   showsTasks: !typesInCard && !replyingToTask, hidesTaskPill: hidesFloatingStatus, isVisible: isVisible,
                                   toggleSidebar: toggleSidebar, questionCoverChanged: { headerCoversQuestion = $0 },
                                   headerHeightChanged: { layout.header = $0; fitMessage() }))
            .scrollEdgeEffectStyle(.soft,for:.top)
            .onChange(of: isVisible) { _, visible in if !visible { focused = false; leaveQuote() } }
            .onChange(of: underArtifact, initial: true) { _, covered in
                // The reader has the keyboard now; keep the chat's draft and quote behind it.
                if covered { focused = false }
            }
            .task(id: workspace.typing == thread.id && canUseComposer) {
                // "Reply to task" on a task's page opens its chat ready to type.
                guard workspace.typing == thread.id, canUseComposer else { return }
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 50 : 250)) } catch { return }
                workspace.typing = nil
                if canUseComposer && thread.session.archivedAt == nil { focused = true }
            }
            .onChange(of:focused) { _, value in
                if value && !canUseComposer {
                    focused = false
                    return
                }
                editorFocused = value
                layout.settle(for: .milliseconds(350))
                if value { dropPlace() }
            }
            .onChange(of:editorFocused) { _, value in if !value { focused = false } }
            .onChange(of:thread.session.archivedAt) { _, archived in
                if archived != nil { focused = false; editorFocused = false }
            }
            .onChange(of: hasMessageField) { _, _ in fitMessage() }
            .modifier(OCViewedReply(workspace: workspace, thread: thread,
                visible: transcriptExposed))
            .onChange(of: isVisible) { _, visible in if !visible { afterPanel = nil; panel.open = false } }
            .ocOnScreen(transcriptExposed && phase == .active ? thread.id : nil, in: workspace)
            #if os(iOS)
            .ocClearNotifications(api: workspace.api, sessionID:
                transcriptExposed && phase == .active && workspace.isOpen(thread.id) ? thread.id : nil)
            #endif
            .task(id:thread.id) { await thread.appear() }
            // A retained thread may sync with no conversation on screen. Only
            // a visible conversation needs to discover this optional action.
            .task(id: messageDeletionRead) {
                guard messageDeletionRead != nil else { return }
                await thread.refreshMessageDeletions()
            }
            .task(id: voiceHistoryScope) {
                guard isVisible, phase == .active, workspace.isOnline else { return }
                await thread.voiceCaptions?.load(sessionID: thread.id, refresh: true)
            }
            .task(id: switchScope) { await loadFallbacks() }
            .task(id: directionRequest) {
                guard let request = directionRequest else { return }
                await OCTaskDirections.find(request, client: thread.client) { directions = $0 }
            }
            .onDisappear {
                leaveQuote()
                thread.flushDraft()
            }
            .background {
                OCOwnBody {
                    Color.clear.accessibilityHidden(true)
                        .onChange(of: thread.composer.text) { _, _ in thread.saveDraftSoon() }
                        .onChange(of: thread.composer.replyTo) { _, reply in if reply != nil, canUseComposer { focused = true } }
                        .onChange(of: thread.composer.editing?.correction) { _, message in if message != nil, canUseComposer { focused = true } }
                }
            }
            .sheet(item:$messagePanel) { $0.content(api:workspace.api).environment(\.ocDecisionApp, app).preferredColorScheme(forcedScheme) }
            .alert(quoteIssue ?? "", isPresented: Binding(get: { quoteIssue != nil }, set: { if !$0 { quoteIssue = nil } })) {
                Button("OK") {}
            }
            .photosPicker(isPresented:$photoPicker,selection:$photos,matching:.images,preferredItemEncoding:.current)
            .fileImporter(isPresented:$filePicker, allowedContentTypes:[.item], allowsMultipleSelection:true) { result in
                do { loadFiles(try result.get()) }
                catch { thread.failAttachment(OCError("Choose a readable file."), from: .files) }
            }
            .onChange(of:photos) { _, choices in
                guard !choices.isEmpty else { return }
                loadPhotos(choices)
            }
    }

    #if os(iOS)
    private func openTasksBySwipe() {
        app.workspace?.saveDrafts()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            let savesPreference = app.widgetActivityVisit == nil
            if app.canReturnToTasks(in: room) { app.toggleTasks(in: room) } else { app.openTasks(room: room) }
            if savesPreference, split, UIDevice.current.userInterfaceIdiom == .pad { remembersTasks = true }
        }
    }
    #endif

    /// The words the conversation above this task is known to have sent it.
    private var knownDirections: Set<String> {
        directions.union(OCTaskDirections.known[thread.id] ?? [])
    }

    private var directionRequest: OCTaskDirections.Request? {
        guard isVisible, phase == .active, workspace.isOnline, let parent = thread.session.parentID else { return nil }
        let open = thread.timelineRows.filter { OCMessageSender.needsParent($0.raw, text: $0.text) }
        let queued = queuedPrompts.filter { OCMessageSender.needsParent($0.raw, text: $0.text) }
        let texts = open.compactMap(\.text) + queued.compactMap(\.text)
        guard !texts.isEmpty else { return nil }
        return .init(task: thread.id, parent: parent, texts: texts, since: open.compactMap(\.createdAt).min(),
                     latest: queued.isEmpty ? open.compactMap(\.createdAt).max() : nil)
    }

    private func sender(_ raw: OCValue, text: String?, known: Set<String>) -> String? {
        OCMessageSender.of(raw, text: text, parentID: thread.session.parentID, directions: known)?
            .title(in: workspace.sessions, parentID: thread.session.parentID)
    }

    private var switchScope: SwitchScope {
        SwitchScope(session: thread.id, messages: thread.timelineRows.filter { $0.type == "model-switched" }.map(\.id),
                    active: isVisible && phase == .active && workspace.isOnline)
    }

    private struct SwitchScope: Equatable {
        let session: String
        let messages: [String]
        let active: Bool
    }

    /// OpenCode records that the model changed. The fallback plugin knows when it made the change, and why.
    private func loadFallbacks() async {
        let scope = switchScope
        fallbacks = fallbacks.filter { scope.messages.contains($0.key) }
        guard scope.active, !scope.messages.isEmpty else { return }
        // The message can arrive just before the plugin saves its reason.
        for delay in [0, 1, 3] {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled,
                  let changes = try? await OCFallbackClient(api: workspace.api).changes(session: thread.id, directory: thread.directory),
                  !Task.isCancelled else { return }
            let found = OCFallbackChange.matched(changes, to: thread.timelineRows)
            if fallbacks != found { fallbacks = found }
            guard let last = thread.timelineRows.last(where: { $0.type == "model-switched" }), found[last.id] == nil,
                  let created = last.createdAt, abs(created.timeIntervalSinceNow) < 60 else { return }
        }
    }

    private var voiceHistoryScope: VoiceHistoryScope {
        VoiceHistoryScope(session: thread.id, directory: thread.directory, workspace: thread.session.workspaceID,
                          active: isVisible && phase == .active && workspace.isOnline)
    }

    private struct VoiceHistoryScope: Equatable {
        let session: String
        let directory: String
        let workspace: String?
        let active: Bool
    }

    /// A Mac workspace with a single empty conversation is brand new.
    private var isFirstConversation: Bool {
        app.server.local && workspace.sessions.count == 1 && thread.session.isSidebarRoot
            && workspace.sessions.first?.id == thread.id
    }

    private func ask(_ idea: String) {
        // Never replace something the person already started writing.
        guard !thread.draftReadFailed, workspace.isOnline, !importing,
              thread.composer.text.isEmpty, thread.composer.files.isEmpty,
              thread.composer.visitorFeedback == nil else { return }
        thread.composer.text = idea
        Task { await thread.submit() }
    }

    @ViewBuilder private func captionBlocks(_ captions: [OCLiveTranscript]) -> some View {
        if let history = thread.voiceCaptions {
            ForEach(captions) { caption in
                OCLiveCaptionBlock(transcript: caption, history: history, reading: keepReading, expanded: $expanded)
            }
        }
    }

    private func open(_ item: OCOpened) {
        focused = false
        keepReading()
        app.open(item, room: room, from: thread)
    }

    private func leaveQuote() {
        layout.quoteLookup?.cancel()
        thread.leaveQuote()
    }

    /// Finds the message an answer quotes, reading earlier pages when it isn't on screen yet.
    private func show(_ reply: OCReplyTo) {
        guard !reply.isPlan else { return }
        keepReading()
        layout.quoteLookup?.cancel()
        layout.quoteLookup = Task {
            do { try await thread.loadQuotedMessage(reply.messageID) }
            catch {
                if !Task.isCancelled { quoteIssue = error.localizedDescription }
                return
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            let target = OCQuotedTarget(reply)
            quoted = target
            try? await Task.sleep(for: .seconds(1.6))
            if quoted == target { quoted = nil }
        }
    }

    private var messageDeletionRead: UUID? {
        isVisible && workspace.isOnline && thread.connected ? thread.messageDeletions.generation : nil
    }

    private func gapFillButton(_ gap: String) -> some View {
        Button(thread.paging ? "Loading…" : "Earlier messages") {
            Task { await loadEarlier(asked: true) }
        }
        .disabled(thread.paging)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(OCOpenedPart.space)).maxY }
            action: { layout.gapFrame = (gap, $0) }
    }

    private func transcript(hidesFloatingStatus: Bool) -> some View {
        let rows = thread.timelineRows
        let captions = thread.voiceCaptions.map { Array($0.captions.values) } ?? []
        let placement = OCLiveCaptionPlacement(captions: captions, messages: rows, hasEarlier: thread.older != nil)
        let historyGaps = thread.projectedHistoryGaps(in: rows)
        let gaps = Set(historyGaps.keys)
        let childLinks = OCTranscriptChildIndex(messages: rows, children: thread.transcriptChildren, parentID: thread.id,
                                               projectID: thread.session.projectID, gaps: gaps)
        let before = Set(placement.before.keys)
        let written = OCConversationRows.visible(rows, links: childLinks, captionsBefore: before,
                                                 fallbacks: Set(fallbacks.keys), gaps: gaps)
        let started = OCStartedTasks(starts: workspace.starts.shown(in: thread.id, children: thread.transcriptChildren),
                                     children: thread.childrenForStartedRows, messages: written, hasEarlier: thread.older != nil,
                                     keeping: before, gaps: Set(thread.projectedHistoryGaps(in: written).keys))
        let messages = written.filter { !started.folded.contains($0.id) }
        let list = messageList(messages: messages, started: started, childLinks: childLinks,
                               placement: placement, hasCaptions: !captions.isEmpty, historyGaps: historyGaps)
        #if os(iOS)
        let connection = workspace.decisionConnection
        #endif
        return ScrollViewReader { proxy in
            conversation(list, shown: Set(messages.map(\.id)))
                .overlay(alignment: .top) {
                    if !thread.loaded && thread.hasReadableHistory && thread.error == nil {
                        OCUpdatingLabel(suppressed: hidesFloatingStatus)
                    }
                }
                .onChange(of: quoted) { _, target in
                    if let target { scrollToQuote(target, in: messages, using: proxy) }
                }
                #if os(iOS)
                .modifier(OCRevealNotificationDecision(
                    hint: notificationDecision, cards: decisions.map(\.anchor), shown: cardsInView, client: thread.client,
                    connection: connection, refresh: OCNotificationDelegate.decisionRefresh, timeout: workspace.reconnectTimeout,
                    stillHere: { connection == workspace.decisionConnection && canRevealNotificationDecision },
                    moved: { layout.dragged },
                    decisionRevision: { workspace.decisionEventRevision },
                    decisionChanged: { workspace.decisionChanged(for: $0, since: $1) },
                    refreshCards: { request, rows, revision in
                        let hint = notificationDecision
                        return await workspace.showVerifiedDecision(request, rows: rows, in: thread, revision: revision) {
                            hint != nil && hint == notificationDecision
                        }
                    }, reveal: { anchor in
                        guard canRevealNotificationDecision, decisions.contains(where: { $0.anchor == anchor }) else { return false }
                        leaveEarlierPlace()
                        let ready = !layout.part.hidesBelow
                        if !ready { lay(.init(end: true)) }
                        let dragged = layout.dragged
                        go(when: ready) {
                            guard layout.dragged == dragged else { return }
                            jump(chosen: false)
                            layout.paused = true
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { proxy.scrollTo(anchor, anchor: .top) }
                            // Without an animation nothing tells that the page has arrived.
                            if reduceMotion { stayWhereItLands() }
                        }
                        return true
                    }))
                #endif
        }
    }

    #if os(iOS)
    private var canRevealNotificationDecision: Bool {
        isVisible && phase == .active && !app.coversChat(in: room) && messagePanel == nil && app.tab == .chat
            && app.workspace === workspace && workspace.activeID == thread.id
    }

    private var notificationDecision: OCNotificationDecisionHint? {
        guard canRevealNotificationDecision else { return nil }
        return OCNotificationDelegate.decisionHint(api: workspace.api, conversationID: thread.id)
    }

    private func refreshChatForRequest() async {
        // Retry the request before ordinary history and the sidebar.
        if let hint = notificationDecision { OCNotificationDelegate.refreshDecisionHint(hint) }
        await workspace.synchronize(chat: thread)
    }
    #endif

    private struct OCQuoteLocation {
        /// The item or row that proves the quote is available and, when folded, owns the disclosure.
        let id: String
        /// The rendered entry inside that disclosure, which can be smaller than the whole item.
        let scroll: String
        let disclosure: String?
    }

    /// Where a quoted part is actually shown: its own row, a folded note, or a message inside a disclosure.
    private func quoteLocation(for target: OCQuotedTarget) -> OCQuoteLocation? {
        let items = layout.items
        let corrected = items.first { $0.correctionIDs.contains(target.messageID) }?.id
        let messageID = corrected ?? target.messageID
        if let item = items.first(where: { $0.notes.contains { $0.id == target.partID } }),
           let note = item.notes.first(where: { $0.id == target.partID }) {
            return .init(id: item.id, scroll: note.id, disclosure: note.handoff.map { "handoff-" + $0 } ?? item.id)
        }
        if let item = items.first(where: { $0.id == messageID || $0.messages.contains { $0.id == messageID } }) {
            guard let row = item.messages.first(where: { $0.id == messageID }) else {
                return .init(id: item.id, scroll: item.id, disclosure: item.compact || !item.showsMessage ? item.id : nil)
            }
            if item.compact || !item.showsMessage {
                let shownRow = messageID == item.id && item.showsMessage
                    || OCInternalMessages.backgroundText(row)?.contains(where: { !$0.isWhitespace }) == true
                return .init(id: item.id, scroll: shownRow ? messageID : item.id, disclosure: item.id)
            }
            if row.type == "user", OCInternalMessages.isInternalInput(row) {
                return .init(id: messageID, scroll: messageID, disclosure: messageID)
            }
            return .init(id: messageID, scroll: messageID, disclosure: nil)
        }
        return nil
    }

    private func scrollToQuote(_ target: OCQuotedTarget, in messages: [OCMessage], using proxy: ScrollViewProxy) {
        let location = quoteLocation(for: target)
        let id = location?.id ?? layout.items.first { $0.correctionIDs.contains(target.messageID) }?.id ?? target.messageID
        let scroll = location?.scroll ?? id
        let disclosure = location?.disclosure
        let wasOpen = disclosure.map { expanded.contains($0) } ?? true
        if let disclosure { expanded.insert(disclosure) }
        let known = Set(layout.items.map(\.id))
        do { try viewport.departure.jump(to: id, in: messages, also: known, nearBottom: viewport.nearBottom) }
        catch {
            quoted = nil
            quoteIssue = error.localizedDescription
            return
        }
        let ready = layout.items.indices.filter { !layout.part.range.contains($0) }
            .allSatisfy { index in !layout.items[index].messages.contains { $0.id == id } }
        if !ready { lay(.init(place: [id])) }
        go(when: ready && wasOpen) {
            jump()
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { proxy.scrollTo(scroll, anchor: .center) }
        }
    }

    /// A row that wasn't laid out has to be before the scroll view can go to it.
    private func go(when ready: Bool, _ scroll: @escaping @MainActor () -> Void) {
        if ready { return scroll() }
        jump()
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            scroll()
        }
    }

    /// The scroll view is about to go to a row by its name, and the line to keep is the one it gets to.
    private func jump(chosen: Bool = true) {
        layout.jumpChooses = chosen
        layout.stopTap()
        layout.stopHeading()
        layout.jumping = .now.advanced(by: .seconds(1))
        suggestionTail = nil
        refreshSuggestionTailPadding()
        follow = false
    }

    /// Where the reader was before can hide the end, or take them back there afterwards.
    private func leaveEarlierPlace() {
        layout.placed = true
        layout.line = nil
        if layout.part.searches { endSearch() }
    }

    private func stayWhereItLands() {
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !follow, .now < layout.jumping else { return }
            layout.jumping = .now
            stay(at: layout.top, chosen: layout.jumpChooses)
        }
    }

    /// Which rows are laid out this time. They stay the same ones until the reader needs others.
    private func layOut(_ items: [OCInternalMessages.Item], rows: [OCMessage]) -> OCTranscriptSpan.Part {
        _ = relaid
        let part = OCTranscriptSpan.part(returning ?? layout.span, of: items, rows: rows)
        (layout.items, layout.part, layout.span) = (items, part, part.span)
        return part
    }

    private func messageList(messages: [OCMessage], started: OCStartedTasks, childLinks: OCTranscriptChildIndex,
                             placement: OCLiveCaptionPlacement, hasCaptions: Bool, historyGaps: [String: String]) -> some View {
        let rows = thread.timelineRows
        let maskVersion = thread.messageDeletions.maskVersion
        let readable = thread.hasReadableHistory || !placement.before.isEmpty || !placement.tail.isEmpty
        let openingHistory = (!thread.loaded || !thread.historyVisibilityReady) && !readable && thread.error == nil
        let showsEarlier = thread.older != nil && !openingHistory
        let clearsPill = OCTaskPill.HistoryClearance.needed(replyingToTask: replyingToTask, readable: readable,
                                                          showsEarlier: showsEarlier, loaded: thread.loaded, messages: messages)
        let compactTail = compactEditing ? messages.last { $0.type == "assistant" }?.id : nil
        let artifacts = thread.transcriptArtifacts
        let shown = Set(messages.map(\.id))
        // Don't show a screen of handoffs while looking for the conversation. If the
        // short look ends before it, leave Earlier messages available for a longer look.
        let showTranscript = readable || (thread.loaded && thread.older == nil)
        // A tool-only receipt has a place of its own but does not expose the rest of its hidden row.
        let transcriptRows: [OCMessage] = if showTranscript {
            rows.filter { shown.contains($0.id) || artifacts[$0.id] != nil }
        } else if thread.loaded {
            messages.filter(OCConversationRows.hasInspection)
        } else {
            []
        }
        let linkedTasks: Set<String> = started.rows.isEmpty ? [] : childLinks.linkedTasks(in: messages)
        let empty = thread.loaded && !thread.working && thread.older == nil && transcriptRows.isEmpty && started.rows.isEmpty &&
            queuedPrompts.isEmpty && !thread.hasPendingDelivery && !hasCaptions &&
            (thread.session.parentID != nil || !rows.contains(where: OCInternalMessages.isWorkerReport))
        let primary = thread.session.appearance.primary && thread.session.isSidebarChannel && !replyingToTask
        let deletable = isVisible && workspace.canDeleteMessages(in: thread) ? thread.deletableMessageIDs : []
        let known = knownDirections
        let reactions = thread.reactions
        let updates = OCMessageUpdate.read(rows)
        let receipts = OCPermissionReceipt.placed(workspace.permissionReceipts.filter { $0.place == thread.id },
                                                  rows: rows.map(\.id), shown: Set(messages.map(\.id)))
        let sentDecisions = placedDecisions(messages)
        let offers = isVisible && !importing && !replyingToTask ? thread.replyFollowUpsByMessage().filter {
            !workspace.starts.offered(by: $0.key)
        } : [:]
        let writing = thread.working ? rows.last(where: { $0.type == "assistant" && $0.finish == nil })?.id : nil
        let liveTail = rows.last?.id
        let retryable = !thread.working && !thread.waitingForUser && isVisible ? OCMadeMedia.retryable(in: rows) : nil
        // The composer's list is only there to open while the failure is still the last word.
        let failed = !thread.working && thread.session.archivedAt == nil && isVisible
            ? rows.last(where: { $0.type == "assistant" || $0.type == "user" }).flatMap {
                $0.type == "assistant" && $0.raw["error"] != .null ? $0.id : nil
            } : nil
        let driveFiles = OCDriveFile.placed(in: rows, shown: Set(messages.map(\.id)), working: thread.working)
        let briefPlace = primary && thread.loaded && !empty ? OCDailyBrief.arrived(in: workspace).flatMap {
            OCPlacedSuggestions.place($0, in: messages, hasEarlier: thread.older != nil)
        } : nil
        let suggested = placedSuggestions(messages)
        let coordinator = thread.session.parentID == nil
        // Quotes navigate the finished projection; only transcript content can keep a row visible.
        let keeping = Set(messages.compactMap { message -> String? in
            let id = message.id
            if placement.before[id] != nil { return id }
            if OCInternalMessages.keepsMetadata(on: message, updated: updates[id] != nil,
                                                reacted: reactions[id].agent != nil, linked: !childLinks[id].isEmpty,
                                                coordinator: coordinator) { return id }
            if receipts[id] != nil || sentDecisions[id] != nil || artifacts[id] != nil || driveFiles[id] != nil { return id }
            if suggested[.after(id)] != nil || started.rows[.after(id)] != nil || briefPlace == .after(id) { return id }
            if workspace.proposals.opened(replyTo: id) != nil { return id }
            return nil
        })
        let taskAnchors = Set(messages.filter { childLinks.showsTasks(for: $0) }.map(\.id))
        let watches = coordinator && watchesHandoffFolds
        let priorPage = layout.foldPage
        let projection = OCInternalMessages.project(in: rows, shown: Set(transcriptRows.map(\.id)),
                                                    keeping: keeping.union(artifacts.keys), preserving: taskAnchors,
                                                    unreadAnchor: unreadStart, coordinator: coordinator,
                                                    quietTurns: thread.quietTurns, removed: thread.messageDeletions.removedIDs,
                                                    hasEarlier: thread.transcriptStartMayBeMissing,
                                                    liveStep: thread.liveBackgroundStep,
                                                    releasedParts: thread.releasedBackgroundParts, gaps: historyGaps,
                                                    watchingHandoff: watches ? priorPage?.visibleParts ?? [] : [],
                                                    correctionHistory: thread.messageDeletions.removedIDs.isEmpty ? nil : thread.transcriptRows,
                                                    taskLinks: childLinks.taskLinks(in:))
        let newest = OCTranscriptArrival.newest(in: projection.items, shown: shown)
        let newestReply = newest?.type == "assistant" ? newest?.id : nil
        let finishedReply = newestReply != nil && newest?.finish != nil
        let visibleParts = watches ? projection.watchedHandoffParts(visibleTail: newest) : []
        let folds = watches && priorPage?.watches == true && newestReply != nil &&
            foldMotion == nil && layout.current?.tailOffset != nil
            ? projection.foldedWatchedHandoff.subtracting(rejectedFoldParts) : []
        let keepSpace = watches && foldMotion?.latest == newestReply
        // The initial history is already paged by OpenCode. Lay out
        // the visible messages at real heights, including while the
        // keyboard and dock are changing the available space.
        let savedEnd = thread.loaded ? nil : thread.transcriptEndMessage
        let pinnedEnd = viewport.returningToEndAfter ?? savedEnd
        let returnAnchor: UnitPoint? = pinnedEnd.map { newest?.id == $0 ? .bottom : .top }
        let part = layOut(projection.items, rows: rows)
        return ScrollView {
            let content = VStack(alignment: .leading, spacing: 14) {
                // The kept copy can start later than the conversation. If the button only came with the server's answer,
                // it would push down what is being read.
                if part.hidesAbove || thread.historyGaps.isEmpty &&
                    (showsEarlier || !openingHistory && !rows.isEmpty && thread.transcriptStartMayBeMissing) {
                    Button(thread.paging ? "Loading…" : "Earlier messages") {
                        Task { await loadEarlier(asked: true) }
                    }
                    .frame(maxWidth:.infinity).disabled(thread.paging)
                }
                if openingHistory {
                    ProgressView("Opening conversation…").frame(maxWidth:.infinity)
                }
                // Offline, a question the task is waiting on can't be read, so don't say it never started.
                if empty && (thread.waitingForUser || (thread.session.parentID != nil && !workspace.isOnline)) {
                    if thread.session.parentID != nil {
                        Text("Nothing has been written yet.")
                            .foregroundStyle(palette.muted).frame(maxWidth: .infinity)
                            .padding(.vertical, 38)
                    }
                } else if empty && isFirstConversation {
                    OCFirstConversation(ask: ask)
                } else if empty && !primary {
                    if thread.session.parentID == nil {
                        OCPaintedEmpty(scene: .start, title: String(localized: "A fresh start"),
                                       detail: String(localized: "Start a conversation in \(thread.session.displayName)."))
                    } else {
                        Text("This task hasn’t started. Send a message to tell it what to do.")
                            .foregroundStyle(palette.muted).frame(maxWidth:.infinity)
                            .padding(.vertical,38)
                    }
                }
                if !part.hidesAbove {
                    if briefPlace == .top { brief(empty: false) }
                    suggestions(suggested[.top])
                    startedTasks(started.rows[.top], linkedTasks: linkedTasks)
                }
                ForEach(projection.items[part.range]) { item in
                    if let gap = item.gap {
                        if gap == thread.historyGaps.last?.id {
                            gapFillButton(gap)
                        } else {
                            Text("Messages not loaded").foregroundStyle(palette.muted)
                        }
                    }
                    if item.compact {
                        // The button keeps its full touch area; use less of the
                        // surrounding stack gap on a low-priority row.
                        internalMessages(item.forDisclosure, known: known, childLinks: childLinks, updates: updates, reactions: reactions)
                            .ocReadingRow(item.messages.map(\.id), group: true, in: layout.rows)
                            .padding(.vertical, -4)
                    }
                    if item.showsMessage {
                        let anchor = item.first
                        if shown.contains(anchor.id) {
                            let proposal = workspace.proposals.opened(replyTo: anchor.id)
                            captionBlocks(placement.before[anchor.id] ?? [])
                            if anchor.id == unreadStart { OCUnreadDivider() }
                            let message = item.displayedMessage ?? anchor
                            let handoffNotes = message.type == "assistant" ? item.notes : []
                            let bubble = OCMessageView(inspect: { panel in
                                keepReading()
                                messagePanel = panel
                            }, message: message, expanded: $expanded, selecting: $selectingText, expandedKeys: expanded, selectedKey: selectingText,
                            reading: keepReading, taskIndex: childLinks,
                            workspace: workspace, thread: thread, reads: taskDecisionReads,
                            activeChildren: thread.active, connected: thread.connected, archived: thread.session.archivedAt != nil,
                            isVisible: isVisible, offersDelete: deletable.contains(message.id),
                            sender: sender(message.raw, text: message.text, known: known),
                            edited: item.edited,
                            writing: message.id == writing, reactions: reactions[anchor.id], updates: updates[anchor.id] ?? [], fallback: fallbacks[anchor.id],
                            followUps: proposal == nil ? offers[message.id] ?? [] : [],
                            onFollowUp: { action in accept(action, message: message) },
                            askAgain: message.id == retryable ? { request in
                                latest()
                                Task { await thread.askAgain(request) }
                            } : nil,
                            changeModel: message.id == failed ? {
                                keepReading()
                                panel.open = true
                                panel.page = .models
                            } : nil,
                            openChild: { child in
                                keepReading()
                                app.releaseReaderChat(in: room)
                                workspace.openLinkedTask(child)
                            }, openQuote: show, handoffNotes: handoffNotes,
                            receivesLiveWords: message.id == liveTail && message.type == "assistant" && message.finish == nil)
                            if item.displayedMessage != nil {
                                bubble.equatable()
                                .environment(\.ocArtifactDelivery, .init(session: thread.id, message: message.id))
                                .environment(\.ocCompactChatEditing, message.id == compactTail)
                                .modifier(OCUpdatedMessage(id: anchor.id, aliases: item.correctionIDs.sorted(),
                                                           updates: updates[anchor.id] ?? [], live: thread.loaded && thread.connected && isVisible,
                                                           handoffCount: handoffNotes.count,
                                                           newestReply: message.id == newestReply ? message.id : nil,
                                                           newestReplyFinished: message.id == newestReply && finishedReply,
                                                           measuredReply: measuredNewestReply,
                                                           maskVersion: maskVersion, rows: layout.rows,
                                                           shown: { layout.top...(layout.top + max(0, layout.current?.viewport ?? 0)) }, grew: keepEnd))
                                .overlay {
                                    if let quoted, quoted.messageID == anchor.id || item.correctionIDs.contains(quoted.messageID) {
                                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                                            .strokeBorder(palette.accent, lineWidth: 2).padding(-4)
                                            .allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                }
                            } else if let emoji = reactions[anchor.id].agent {
                                OCReactionPills(agent: emoji, owner: nil, remove: nil)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            if let proposal {
                                OCProposalCard(workspace: workspace, proposal: proposal, typing: answering,
                                               collapse: { collapseSuggestionPosition(nil) {
                                                   workspace.proposals.close(proposal, in: .reply)
                                               } })
                                    .ocProposalReveal(proposal.id)
                                    .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                            }
                        }
                        ForEach(artifacts[anchor.id] ?? []) { artifact in
                            let delivery = OCArtifactItem.Delivery(session: thread.id, message: anchor.id)
                            OCArtifactCard(artifact: artifact, workspace: workspace, delivery: delivery, isVisible: isVisible) {
                                let item = $0.shown(in: thread.id).delivered(in: delivery.session, by: delivery.message)
                                if workspace.showsArtifactDelivery(item.delivery) { open(.artifact(item)) }
                            }
                            .ocReadingRow([anchor.id + " " + artifact.id], in: layout.rows)
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                        }
                        if shown.contains(anchor.id) {
                            receiptRows(receipts[anchor.id])
                            decisionLines(sentDecisions[anchor.id])
                            ForEach(driveFiles[anchor.id] ?? []) { file in
                                OCDriveFileCard(file: file, drive: .init(api: workspace.api, directory: thread.directory),
                                                isVisible: isVisible, onOpen: showDrive)
                                .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                            }
                            if briefPlace == .after(anchor.id) { brief(empty: false) }
                            suggestions(suggested[.after(anchor.id)])
                            startedTasks(started.rows[.after(anchor.id)], linkedTasks: linkedTasks)
                        }
                    }
                }
                .onChange(of: OCTranscriptArrival(id: newest?.id, reply: newestReply != nil,
                                                  loaded: thread.historyVisibilityReady &&
                                                      (thread.loaded || (savedEnd != nil && thread.hasLiveTranscript)),
                                                  active: phase == .active && isVisible, maskVersion: maskVersion,
                                                  unfinished: newestReply != nil && newest?.finish == nil), initial: true) { _, after in
                    received(after)
                }
                // Announce only the transition from a held step to a visible
                // reply in this chat, without moving VoiceOver's focus.
                .onChange(of: projection.heldReply) { previous, _ in
                    guard let previous, announcedBackgroundReply != previous,
                          phase == .active, isVisible,
                          projection.items.contains(where: { item in
                              item.id == previous && item.showsMessage && item.first.raw["error"] == .null &&
                                  item.first.parts.contains { item.first.words(in: $0) != nil }
                          }) else { return }
                    announcedBackgroundReply = previous
                    AccessibilityNotification.Announcement(String(localized: "New reply")).post()
                }
                // The rest belongs below the newest message.
                if !part.hidesBelow {
                    if let gap = thread.historyGaps.last, !projection.items.contains(where: { $0.gap == gap.id }) {
                        Button(thread.paging ? "Loading…" : "Earlier messages") {
                            Task { await loadEarlier(asked: true) }
                        }
                        .disabled(thread.paging)
                    }
                    if showsEarlier, let gap = thread.trailingHistoryGap(in: historyGaps) {
                        gapFillButton(gap)
                    }
                    captionBlocks(placement.tail)
                    receiptRows(receipts[nil])
                    decisionLines(sentDecisions[nil])
                    queuedRows(started, known: known, childLinks: childLinks)
                    localRows(childLinks)
                    // In short landscape editing the header already says Working.
                    // The duplicate footer can take the only readable reply line.
                    if !compactEditing && thread.working && !thread.waitingForUser && !privateCards {
                        OCWorkingPill(thread: thread, active: isVisible && thread.connected)
                    }
                    // Even an empty making stack gets spacing in the transcript.
                    if thread.loaded, workspace.isOnline,
                       !compactEditing || !OCMakingCards.knownJobs(workspace: workspace, sessionID: thread.id).isEmpty {
                        OCMakingCards(workspace: workspace, thread: thread, active: isVisible && thread.connected)
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    }
                    if !thread.working && !thread.waitingForUser && thread.loaded && workspace.isOnline {
                        OCTaskLiveRow(workspace: workspace, thread: thread)
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    }
                    // Before anything is written, the brief greets the owner.
                    if primary, thread.loaded, empty, !thread.waitingForUser, !isFirstConversation { brief(empty: true) }
                    #if os(iOS)
                    if primary, thread.loaded, isVisible, workspace.isOnline {
                        OCNotificationOffer(api: workspace.api, chatID: thread.id)
                    }
                    #endif
                    if !thread.working, let need = OCAccessNeed.latest(in: rows), !declinedAccess.contains(need.id) {
                        OCAccessCard(need: need, ready: { Task { await thread.sendAccessReady(need) } },
                                     dismiss: { declinedAccess.insert(need.id) })
                            .id(need.id)
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    }
                    ForEach(decisions, id: \.anchor) { ask in
                        decisionCard(ask).id(ask.anchor).ocArrivesInView(ask.id, visible: isVisible)
                            .ocWatchBounds(.decisionCard, in: thread.id, when: isVisible)
                            .modifier(OCItemInView(id: ask.id, shown: $cardsInView, measured: ask.permission ? nil : { frame in
                                layout.questionFrames[ask.id] = frame
                            }))
                    }
                    ForEach(workspace.secrets(in: thread.id)) { request in
                        secretCard(request)
                            .ocWatchBounds(.decisionCard, in: thread.id, when: isVisible)
                            .modifier(OCItemInView(id: request.id, shown: $cardsInView))
                    }
                    ForEach(workspace.takeovers(in: thread.id)) { ask in
                        OCTakeoverCard(ask: ask, workspace: workspace)
                            .ocWatchBounds(.decisionCard, in: thread.id, when: isVisible)
                            .modifier(OCItemInView(id: ask.id, shown: $cardsInView))
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    }
                }
            }
            .padding(.horizontal, compactEditing ? 8 : 16)
            .padding(.top, 12).padding(.bottom, compactEditing ? 0 : 12)
            // A cached first row can be at the scroll limit before the server finds any earlier page.
            .modifier(OCTaskPill.HistoryClearance(enabled: clearsPill))
            .frame(maxWidth:760).frame(maxWidth:.infinity)
            .coordinateSpace(.named(OCOpenedPart.space))
            .environment(\.ocOpenedParts, layout.parts)
            .environment(\.ocOpenChatSettingsLink, OCOpenChatSettingsLink(app: app, thread: thread, isVisible: isVisible, room: room))
            .environment(\.ocOutOfSight, !isVisible)
            OCTranscriptFoldTail(minimum: max(suggestionTail?.minimum ?? 0, folds.isEmpty ? 0 : priorPage?.size.height ?? 0),
                                 reading: readingRoom, spare: max(0, (layout.current?.viewport ?? 0) - 80)) {
                VStack(spacing: 0) {
                    content.onGeometryChange(for: OCTranscriptFoldPage.self) { proxy in
                        OCTranscriptFoldPage(size: proxy.size, latest: newestReply, finishedReply: finishedReply,
                                             visibleParts: visibleParts, watches: watches, folds: folds)
                    } action: { _, page in
                        measureFoldPage(page)
                    }
                    Color.clear.frame(height: keepSpace ? foldPadding : 0)
                        .id(keepSpace ? foldMotion?.id : nil)
                        .accessibilityHidden(true)
                }
            }
        }
        .task(id: foldMotion?.id) { await easeFoldMotion() }
        .background {
            if offersSuggestions {
                OCSuggestionReader(workspace: workspace, channel: thread.session, visible: isVisible)
            } else if thread.loaded, thread.session.appearance.primary, thread.session.isSidebarChannel, !replyingToTask {
                OCSuggestionReader(workspace: workspace, channel: nil, visible: isVisible)
            }
        }
        .onAppear {
            #if os(macOS)
            thread.macLasso = macLasso
            #endif
            if !thread.loaded { viewport.returningToEndAfter = thread.transcriptEndMessage }
            layout.rows.changed = keepLine
            // Another conversation can be opened while this one is still gliding.
            thread.leavesTranscript = {
                if reading, layout.draggedTranscript {
                    leaveTranscript()
                } else if layout.visibleEnd?.unfinished == true {
                    thread.transcriptEndMessage = nil
                    clearReturnAnchor()
                }
            }
            keepLine()
            layout.parts.willChange = keepReading
            layout.parts.changed = { openedPart = $0 }
            layout.parts.revealProposal = { revealProposal($0, frame: $1) }
            layout.parts.openArtifact = { url, title, delivery in
                guard let id = OCArtifactViewLink.publication(url, on: workspace.api.baseURL) else { return false }
                if app.workspace === workspace, workspace.showsArtifactDelivery(delivery) {
                    let item = OCArtifactItem(publication: id, linkTitle: title).shown(in: thread.id)
                    open(.artifact(delivery.map { item.delivered(in: $0.session, by: $0.message) } ?? item))
                }
                return true
            }
            layout.parts.openMockup = { item in
                guard app.workspace === workspace, workspace.showsArtifactDelivery(item.delivery) else { return }
                open(.artifact(item.shown(in: thread.id)))
            }
            layout.parts.openFile = { raw in
                guard let path = OCFileLink.inProject(raw, directory: thread.directory) else {
                    // Trying again can't help, so this one is only dismissed.
                    workspace.permissionNotice = String(localized: "That file isn’t in this project’s folder.")
                    return
                }
                if let item = OCArtifactItem(link: path, directory: thread.directory, title: thread.session.sidebarTitle) {
                    return open(.artifact(item))
                }
                keepReading()
                messagePanel = .file(directory: thread.directory, path: path)
            }
            layout.parts.openDrive = openDriveLink
        }
        .onDisappear {
            pendingProposalReveal = nil
            #if os(macOS)
            if macLasso?.chat == thread.id { macLasso?.stop() }
            thread.macLasso = nil
            #endif
            layout.rows.changed = nil
            thread.leavesTranscript = nil
            layout.room?.cancel()
            layout.room = nil
            layout.earlierLook?.cancel()
            layout.earlierLook = nil
            layout.stopTap()
            layout.parts.willChange = nil
            layout.parts.changed = nil
            layout.parts.revealProposal = nil
            layout.parts.openFile = nil
            layout.parts.openDrive = nil
            layout.parts.openArtifact = nil
            layout.parts.openMockup = nil
            layout.foldPage = nil
            endFoldMotion()
        }
        .onChange(of: thread.id) { _, _ in pendingProposalReveal = nil }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                suggestionTail = nil
                refreshSuggestionTailPadding()
                pendingProposalReveal = nil
                #if os(macOS)
                if macLasso?.chat == thread.id { macLasso?.stop() }
                #endif
            }
        }
        .onScrollGeometryChange(for: OCTranscriptOrigin.self) { [reading, returnAnchor] geometry in
            OCTranscriptOrigin(top: (geometry.contentOffset.y + geometry.contentInsets.top).rounded(),
                               inBounds: reading ? OCTranscriptPosition.inBoundsOffset(geometry).rounded() : nil,
                               returningEnd: returnAnchor == .bottom,
                               content: geometry.contentSize.height.rounded(), size: geometry.containerSize,
                               insets: geometry.contentInsets,
                               viewport: (geometry.visibleRect.height - geometry.contentInsets.top - geometry.contentInsets.bottom).rounded())
        } action: { old, origin in
            if origin.reshaped(from: old) {
                layout.settle()
            } else if origin.content != old.content,
                      thread.composerKeys.active || returnAnchor != nil || viewport.measuringArrival {
                // A size-change anchor moves the offset in a later callback of its own.
                layout.settle()
            }
            let told = layout.arrived(at: origin.top)
            // SwiftUI reports status-bar scrolls as idle, as it does some
            // scrollbar and keyboard moves. Exclude known app motion and
            // do not replace a reading line still being found.
            let restoring = !layout.placed && thread.readingPlace != nil
            let unsolicited = isVisible && phase == .active && layout.scrollPhase == .idle
                && !reading && !typesInCard && !restoring && foldMotion == nil
                && .now >= layout.turning && .now >= layout.jumping && !layout.isSettling && !told
                && origin.scrolled(from: old, following: followsEnd)
            if unsolicited {
                handleUnsolicitedScroll(origin)
            } else if suggestionTail != nil, layout.line == nil, !reading, origin.content != old.content {
                stay(chosen: false)
            } else if origin.reshaped(from: old) || origin.content != old.content || .now < layout.turning {
                // While the page takes another width, a glide that was under way can still win over the new place.
                keepLine()
            }
            // The same goes for the end. After a visit to another app the scroll view also keeps the end by itself,
            // but counts the new height of a turned or folded screen twice.
            if follow, .now < layout.turning, origin.top != old.top { align(atOnce: true) }
            makeRoom()
            if origin.returningEnd { layout.returningEndOffset = origin.top }
            // This callback already tracks scrolling. The peak matters only after this swipe saw the end.
            if let offset = origin.inBounds, let furthest = layout.reachedTail?.furthest, offset > furthest {
                layout.reachedTail?.furthest = offset
            }
        }
        // A paused reader must not inherit the opening bottom anchor on a later resize.
        .defaultScrollAnchor(follow && !reading ? .bottom : nil, for:.initialOffset)
        .defaultScrollAnchor(.top, for:.alignment)
        .modifier(OCTranscriptScrollPosition(position: $position, viewport: viewport, layout: layout, composerKeys: thread.composerKeys,
                                             following: follow && !reading && isVisible && foldMotion == nil,
                                             returnAnchor: returnAnchor,
                                             currentY: { layout.current?.typingHandoffOffset }))
        #if os(macOS)
        .background {
            if let macLasso, isVisible {
                OCMacLassoFrame { _, frame in macLasso.transcriptArea = frame }
            }
        }
        #endif
    }

    private func internalMessages(_ item: OCInternalMessages.Item, known: Set<String>, childLinks: OCTranscriptChildIndex,
                                  updates: [String: [OCMessageUpdate]], reactions: OCReactions) -> some View {
        let key = item.id
        let messageIDs = item.messages.map(\.id)
        // If loading earlier messages extended this group at the front, its
        // existing open member still holds the disclosure open.
        let open = item.isOpen(in: expanded)
        let sources = item.messages.compactMap { row -> OCAgentMessageRow.Entry? in
            guard let text = OCInternalMessages.backgroundText(row), text.contains(where: { !$0.isWhitespace }) else { return nil }
            let title: String
            if let task = childLinks.report(row.id) {
                title = String(localized: "From \(task.displayName)")
            } else if row.type == "synthetic" || OCMessage.metadata(row.raw)["source"] == "unbound-check" {
                switch OCMessage.metadata(row.raw)["source"].string {
                case "automation", "unbound-check": title = String(localized: "From a schedule")
                case "subagent": title = String(localized: "From a task")
                default: title = String(localized: "Internal update")
                }
            } else {
                title = sender(row.raw, text: text, known: known) ?? String(localized: "From another agent")
            }
            let emojis = open ? reactions[row.id] : OCReactions.OnMessage()
            return .init(id: row.id, sender: title, text: text, updates: updates[row.id] ?? [],
                         reaction: emojis.agent, target: open ? .init(messageID: row.id, partID: row.id) : nil,
                         date: open ? row.createdAt : nil, ownerReaction: emojis.owner[row.id],
                         highlighted: quoted?.messageID == row.id && quoted?.partID == row.id,
                         delivery: .init(session: thread.id, message: row.id))
        }
        let sourceEntries = sources.map { (item.positions[$0.id] ?? 0, -1, $0) }
        let notes = item.showsMessage && item.first.type == "assistant" ? [] : item.notes
        let noteEntries = notes.map {
            ($0.position, $0.offset, OCAgentMessageRow.Entry(id: $0.id, sender: String(localized: "Coordinator"), text: $0.text,
                                                             taskLinks: childLinks.replyLinks(for: $0.id),
                                                             target: open ? .init(messageID: $0.sourceMessage, partID: $0.id) : nil,
                                                             ownerReaction: open ? reactions[$0.sourceMessage].owner[$0.id] : nil,
                                                             highlighted: quoted?.messageID == $0.sourceMessage && quoted?.partID == $0.id,
                                                             delivery: .init(session: thread.id, message: $0.sourceMessage)))
        }
        let inspections = item.inspections.map {
            ($0.position, Int.max, OCAgentMessageRow.Entry(id: $0.id, sender: String(localized: "Inspection pictures"),
                                                         text: "", pictures: $0.pictures.map(OCMediaItem.attachment)))
        }
        let tasks = item.taskEntries.map {
            ($0.position, $0.link.offset, OCAgentMessageRow.Entry(id: $0.link.id, sender: "", text: "", task: $0.link))
        }
        let entries = (sourceEntries + noteEntries + inspections + tasks)
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { $0.2 }
        // Working notes expand their source update, rather than adding another count to it.
        let count = sources.count + inspections.count + (sources.isEmpty && !notes.isEmpty ? 1 : 0)
        let taskCount = item.taskCount
        let title = OCInternalMessages.disclosureTitle(updates: taskCount == 0 ? max(1, count) : count, tasks: taskCount)
        let openTask: (OCSession) -> Void = { task in
            keepReading()
            app.releaseReaderChat(in: room)
            workspace.openLinkedTask(task)
        }
        let scan: ([OCSession]) -> OCTranscriptTaskReading? = { tasks in
            guard !tasks.isEmpty else { return nil }
            return OCTranscriptTaskReading(tasks: tasks, workspace: workspace, reads: taskDecisionReads,
                                           connected: thread.connected, isVisible: isVisible)
        }
        return OCAgentMessageRow(title: title, text: "", key: key, open: open,
                                 entries: entries, quiet: true, openTask: openTask,
                                 pictureAPI: workspace.api, openPictures: { index, pictures in
                                     self.open(.pictures(pictures, start: index))
                                 }, taskRow: { entry in
                                     OCMessageTaskRow(task: entry.task, partID: entry.partID, workspace: workspace, active: thread.active,
                                                      connected: thread.connected, receipt: entry.receipt, inspect: { panel in
                                         keepReading()
                                         messagePanel = panel
                                     }, reading: scan([entry.task]), open: openTask)
                                 }, taskReading: scan(item.taskEntries.map(\.link.task)), inTranscript: true,
                                 actions: agentMessageActions) {
            keepReading()
            if open { expanded.subtract(messageIDs) } else { expanded.insert(key) }
        }
    }

    private var agentMessageActions: OCAgentMessageActions {
        let canAnswer = isVisible && thread.session.archivedAt == nil
        return .init(thread: thread, canReply: canAnswer, canReact: canAnswer,
                     selecting: $selectingText, reading: keepReading, inspect: { panel in
                         keepReading()
                         messagePanel = panel
                     })
    }

    private func queuedRows(_ started: OCStartedTasks, known: Set<String>,
                            childLinks: OCTranscriptChildIndex) -> some View {
        ForEach(queuedPrompts.filter { queued in
            !started.echoes(queued.raw, text: queued.text, sentAt: queued.createdAt)
        }) { queued in
            VStack(alignment: .trailing, spacing: queued.isOwners ? 0 : 5) {
                if let message = queued.ownerMessage {
                    if OCCorrection.displayEdit(message) != nil {
                        Text("Edit waiting to be applied").font(.footnote).foregroundStyle(palette.muted)
                            .padding(.horizontal, 8)
                    } else {
                        outgoingBubble(message, sent: true, childLinks: childLinks)
                    }
                } else {
                    if let text = queued.text, let from = sender(queued.raw, text: text, known: known) {
                        OCAgentMessageRow(title: from, text: text, key: queued.id, open: expanded.contains(queued.id),
                                          quiet: true, actions: agentMessageActions) {
                            keepReading()
                            if expanded.contains(queued.id) { expanded.remove(queued.id) } else { expanded.insert(queued.id) }
                        }
                    } else if let text = queued.text {
                        let sent = OCSentText.read(queued.raw, text: text)
                        if !sent.pastes.isEmpty {
                            OCSentPastes(pastes: sent.pastes.map { OCPastedText($0) }, open: { paste in
                                keepReading()
                                messagePanel = .pasted(.init(text: paste))
                            }) { paste in
                                Button("Copy text", systemImage: "doc.on.doc") { copyOCTranscriptText(paste.text) }
                            }
                        }
                        if !sent.words.isEmpty || sent.reply != nil {
                            VStack(alignment: .leading, spacing: 9) {
                                if let reply = sent.reply {
                                    OCReplyQuote(reply: reply, ink: palette.userBubbleInk, bar: palette.accent)
                                }
                                if let comments = sent.comments { OCSentCommentsView(sent: comments, ink: palette.userBubbleInk) }
                                else if !sent.words.isEmpty { Text(verbatim: sent.shown) }
                            }
                            .padding(14).background(palette.userBubble, in: RoundedRectangle(cornerRadius: 20))
                            .foregroundStyle(palette.userBubbleInk)
                        }
                    }
                    OCInlineAttachments(api: workspace.api, files: queued.files) { index, pictures in
                        open(.pictures(pictures, start: index))
                    } openFile: { file in
                        keepReading()
                        messagePanel = .attachment(file)
                    }
                }
                OCWaitingNote(showsUpNext: !queued.isOwners, resting: queued.isOwners && thread.canAnswerWaiting(queued.id)) {
                    await thread.answerWaiting(queued.id)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func outgoingBubble(_ message: OCMessage, sent: Bool, childLinks: OCTranscriptChildIndex) -> some View {
        OCMessageView(inspect: { panel in
            keepReading()
            messagePanel = panel
        }, message: message, expanded: $expanded, selecting: $selectingText, expandedKeys: expanded, selectedKey: selectingText,
        reading: keepReading, taskIndex: childLinks,
        workspace: workspace, thread: thread, reads: taskDecisionReads,
        activeChildren: thread.active, connected: thread.connected, archived: thread.session.archivedAt != nil,
        isVisible: isVisible, allowsReply: false, allowsEdit: sent,
        writing: false, followUps: [], onFollowUp: { _ in },
        openChild: { child in
            keepReading()
            app.releaseReaderChat(in: room)
            workspace.openLinkedTask(child)
        }, openQuote: show)
        .equatable()
    }

    private func localRows(_ childLinks: OCTranscriptChildIndex) -> some View {
        let removed = thread.messageDeletions.removedIDs
        let outgoing = thread.localPrompts.filter { !removed.contains($0.id) }
        return ForEach(outgoing, id: \.id) { item in
            if let message = thread.localMessage(item) {
                VStack(alignment: .trailing, spacing: 3) {
                    if item.correction == nil || (item.id == thread.pendingDelivery?.id && !thread.awaitingReceipt) {
                        outgoingBubble(message, sent: false, childLinks: childLinks)
                    }
                    if item.id == thread.pendingDelivery?.id {
                        deliveryStatus(item, showsWords: false)
                    } else {
                        Text("Waiting to send").font(.footnote).foregroundStyle(palette.muted)
                            .padding(.horizontal, 8)
                        if thread.canSendWaiting, item.id == thread.waitingDeliveries.first?.id {
                            OCCardButton("Send now", action: thread.sendWaiting)
                                .accessibilityIdentifier("conversation.waiting.send")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("conversation.local." + item.id)
            }
        }
    }

    /// `messageList` with everything that follows its position. In one piece the compiler gives up on it.
    private func conversation(_ list: some View, shown: Set<String>) -> some View {
        let native = thread.transcriptRows
        let removed = thread.messageDeletions.removedIDs
        let quietTurns = thread.quietTurns
        // Classify turns from native receipts, then keep only visible replies.
        // Reclassifying a masked turn can move its delivery to an earlier row.
        let deliveries: [String] = if thread.session.parentID == nil {
            OCNewReply.delivered(in: native, marked: thread.session.newsAt, quietTurns: quietTurns).compactMap {
                shown.contains($0.id) && !removed.contains($0.id) ? $0.id : nil
            }
        } else {
            OCNewReply.news(in: native, marked: thread.session.newsAt, quietTurns: quietTurns)
                .filter { shown.contains($0) && !removed.contains($0) }
        }
        let latestReply = deliveries.last
        let more = layout.part.hidesBelow
        let delivery = OCVisibleDelivery(ids: deliveries, maskVersion: thread.messageDeletions.maskVersion)
        return list
        .onChange(of: phase == .active && isVisible, initial: true) { wasHere, here in
            if here {
                captureUnread(shown: shown)
                if follow { viewport.revision &+= 1 }
                keepLine()
            } else {
                if wasHere { leaveTranscript() }
                layout.freshArrival = false
                layout.arrivalMotionUntil = nil
                arrivalIdle = thread.session.raw["time"]["idle"].int
                leftAfter = thread.timelineRows.last?.id
                revisionsAtLeave = (thread.snapshotRevision, thread.freshSessionRevision)
                awaitsReply = false
                unreadStart = nil
                waitingForHistory = true
            }
        }
        .onChange(of: phase) { _, new in
            if new == .background { revisionsAtLeave = (thread.snapshotRevision, thread.freshSessionRevision) }
        }
        .onChange(of: thread.session.raw["time"]["idle"].int) { _, _ in captureUnread(shown: shown) }
        .onChange(of: thread.timelineRows.last?.id) { _, _ in captureUnread(shown: shown) }
        .onChange(of: thread.loaded) { _, _ in captureUnread(shown: shown) }
        .onChange(of: thread.snapshotRevision) { _, _ in captureUnread(shown: shown) }
        .onChange(of: thread.freshSessionRevision) { _, _ in captureUnread(shown: shown) }
        .onChange(of: shown) { _, _ in captureUnread(shown: shown) }
        .onChange(of: delivery, initial: true) { _, delivery in
            if thread.session.parentID == nil { captureUnread(shown: shown) }
            newReply.arrived(delivery.ids, in: native,
                             atEnd: (followsEnd && !reading) || (!hasSuggestionTailPadding && layout.current?.clipped != true),
                             removed: removed)
        }
        .onChange(of: follow) { _, following in
            if following {
                newReply.reachedEnd(latestReply, in: native, removed: removed)
                rememberTranscriptEnd()
            } else {
                clearReturnAnchor()
                thread.transcriptEndMessage = nil
            }
        }
        .scrollDismissesKeyboard(.interactively)
        #if os(iOS)
        // An iPhone keyboard has no key to close it, and a short conversation leaves little room to swipe.
        // Buttons, links and a question's own field take their taps first.
        .gesture(TapGesture().onEnded {
            if focused { focused = false }
            else if typesInCard || neighborTypes {
                keyboardTarget?.window?.endEditing(true)
            }
        })
        #endif
        .onScrollPhaseChange { old, current, context in
            layout.scrollPhase = current
            if old == .animating, current == .idle { endGlide() }
            guard isVisible, phase == .active else { return }
            let wasReading = reading
            // A button can take over from a fling. A late phase from that fling isn't a new touch.
            let coasting = current == .decelerating && wasReading
            reading = current == .tracking || current == .interacting || coasting
            if current == .tracking || (current == .interacting && !wasReading) {
                layout.draggedTranscript = false
                layout.swipeStart = current == .tracking ? OCTranscriptPosition.inBoundsOffset(context.geometry) : layout.top
            }
            if current == .interacting {
                clearReturnAnchor()
                layout.draggedTranscript = true
                layout.dragged = Date()
            }
            #if os(macOS)
            if current != .idle, macLasso?.chat == thread.id { macLasso?.stop() }
            #endif
            if reading {
                let unpadded = foldMotion == nil ? unpaddedHeight : layout.foldPage?.size.height
                endFoldMotion()
                layout.stopHeading(); layout.jumping = .now
                dropPlace()
                // Resting a finger on the screen, as for a tap, doesn't leave the end.
                if current == .interacting { layout.paused = false }
                layout.card = nil; layout.resizingQuestion = nil; layout.seenCards = Set(decisions.map(\.id))
                if current == .tracking || !wasReading {
                    layout.reachedTail = nil
                    layout.followingSwipe = if follow {
                        (viewport.atReplyStart ? layout.leadingReply : nil,
                         OCTranscriptPosition.inBoundsOffset(context.geometry, contentHeight: unpadded))
                    } else { nil }
                }
                let sample = OCTranscriptPosition(context.geometry, following: false, more: layout.part.hidesBelow, contentHeight: unpadded)
                if let contact = sample.tailContact { layout.reachedTail = contact }
                if viewport.departure.clipped != sample.clipped { viewport.departure.clipped = sample.clipped }
            }
            if wasReading, !reading {
                if old == .interacting || old == .decelerating {
                    let geometry = context.geometry
                    let realContent = unpaddedHeight
                    let sample = OCTranscriptPosition(geometry, following: false, more: layout.part.hidesBelow,
                                                      contentHeight: realContent)
                    let offset = OCTranscriptPosition.inBoundsOffset(geometry)
                    let unpadded = OCTranscriptPosition.inBoundsOffset(geometry, contentHeight: realContent)
                    let padded = OCTranscriptPosition(geometry, following: false, more: layout.part.hidesBelow)
                    let start = layout.swipeStart ?? offset
                    let atPaddedTail = realContent != nil && !padded.clipped
                        && offset - start > OCTranscriptPosition.tailTouchSlop
                    // Dropping the reservation before an upward scroll reaches the real
                    // end would jump farther than the person scrolled.
                    let held = offset > unpadded + 1 && !atPaddedTail
                    if !held {
                        suggestionTail = nil
                        refreshSuggestionTailPadding()
                    }
                    let atTail = !held && (atPaddedTail || sample.resumesFollowing(from: layout.reachedTail, at: unpadded))
                    swiped(to: offset, atTail: atTail)
                    viewport.departure.wentAway = sample.isAway
                    if follow, sample.needsAlignment, isVisible { viewport.revision &+= 1 }
                } else if old == .tracking, current == .idle, follow, isVisible {
                    // A finger can block alignment while a reply arrives without ever starting a swipe.
                    newReply.reachedEnd(latestReply, in: native, removed: removed)
                    viewport.revision &+= 1
                }
                layout.reachedTail = nil
                layout.followingSwipe = nil
                layout.draggedTranscript = false
                layout.swipeStart = nil
                // Only after the reader's own scroll. A move the app makes must not start another look.
                if current == .idle { loadEarlierNearTop(); makeRoom() }
            } else if current == .idle, !follow, .now < layout.jumping {
                layout.jumping = .now
                stay(chosen: layout.jumpChooses)
            } else if current == .idle, follow, old == .animating || old == .interacting || old == .decelerating {
                // A newer destination can arrive while the scroll view is still animating to an older one.
                // Its content size may not change again once the animation stops.
                let sample = OCTranscriptPosition(context.geometry, following: false)
                let target = sample.followingOffset(newestReply: layout.leadingBounds)
                if abs(target - OCTranscriptPosition.inBoundsOffset(context.geometry)) > 1 {
                    layout.freshArrival = old == .animating
                    viewport.revision &+= 1
                }
            }
        }
        .onScrollGeometryChange(for:OCTranscriptPosition.self) { [following = follow && !reading, more] geometry in
            OCTranscriptPosition(geometry, following: following, more: more)
        } action: { old, next in
            layout.current = next
            let resized = old.viewport != next.viewport || old.bottomInset != next.bottomInset
            if resized || old.width != next.width {
                layout.settle()
            }
            if resized, let tail = suggestionTail {
                suggestionTail = (tail.top, OCSuggestionPaging.minimumContentHeight(top: tail.top, viewport: next.viewport))
                refreshSuggestionTailPadding()
            }
            if old.width > 0, old.width != next.width {
                layout.turning = .now.advanced(by: .seconds(1))
                layout.awaitsReply = layout.leadingBounds.map { $0.width == layout.replyWidth } == true
            }
            layout.replyWidth = layout.leadingBounds?.width
            if resized { endFoldMotion() }
            if foldMotion != nil, follow, !reading {
                // The scroll limit is already easing. Don't issue another scroll on each spacer frame.
                return
            }
            if viewport.nearBottom != next.nearBottom { viewport.nearBottom = next.nearBottom }
            if reading, suggestionTail == nil, old.clipped, let contact = next.tailContact { layout.reachedTail = contact }
            if !follow || reading, viewport.departure.clipped != next.clipped { viewport.departure.clipped = next.clipped }
            if old.clipped, !next.clipped {
                if viewport.departure.wentAway { viewport.departure.wentAway = false }
                if newReply.waits { newReply.reachedEnd(latestReply, in: native, removed: removed) }
                rememberTranscriptEnd()
            }
            if resized || old.width != next.width, old.viewport > 0, next.viewport > 0,
               isVisible, phase == .active, !reading, !focused, !typesInCard, !dictating,
               let question = questionBeingRead(in: old), resizedQuestionOffset(question, in: next) != nil {
                layout.resizingQuestion = question
                viewport.revision &+= 1
                return
            }
            // A temporary tap pause is not a reading scroll. Resizing never rearms follow after a real swipe.
            if resized, old.viewport > 0, old.nearBottom, layout.paused, !follow, !reading, !typesInCard, !choosesInMessage, isVisible,
               thread.readingPlace == nil || .now >= layout.turning {
                latest()
                if .now < layout.turning { align(atOnce: true) }
                return
            }
            if resized, typesInCard { showCardAgain() }
            keepLine()
            // A growing message box or a keyboard leaves less height. After a reply that was there as a whole,
            // the end counts once it no longer fits: its last line stays above the box, not its first one below the header.
            if resized, old.width == next.width, old.viewport > 0, next.viewport > 0, next.viewport < old.viewport,
               follow, !reading, isVisible, !old.clipped || old.nearBottom, layout.hasReadReply,
               let reply = layout.leadingBounds, reply.height > next.viewport {
                clearReplyLead()
            }
            // Something above got shorter, like a card or smaller text. Nobody reads past the end.
            if next.pastEnd, !old.pastEnd || resized || old.content != next.content,
               !follow, !reading, !typesInCard, layout.line == nil, isVisible {
                scroll(to: next.followingOffset(newestReply: nil))
                return
            }
            guard (next.needsAlignment || layout.leadingReply != nil), next.viewport > 0, follow, !reading, isVisible else { return }
            if resized || old.content != next.content || (!old.needsAlignment && next.needsAlignment) || old.pastEnd != next.pastEnd {
                if .now < layout.turning { align(atOnce: true) }
                viewport.revision &+= 1
            }
        }
        .modifier(OCTranscriptViewportActions(viewport: viewport, nearChanged: { near in
            guard near == true, layout.current?.clipped == false, !hasSuggestionTailPadding else {
                if quoted != nil { viewport.departure.wentAway = true }
                return
            }
            viewport.departure.wentAway = false
            newReply.reachedEnd(latestReply, in: native, removed: removed)
        }, align: alignTranscript))
        .refreshable {
            // Pulling at the top asks for what came before. At the beginning it looks for anything new.
            #if os(iOS)
            if notificationDecision != nil {
                await refreshChatForRequest()
                return
            }
            #endif
            if thread.older != nil, thread.connected {
                await loadEarlier(asked: true)
            } else {
                await workspace.synchronize(chat: thread)
                await thread.voiceCaptions?.load(sessionID: thread.id, refresh: true)
            }
        }
        .task(id: OCTranscriptFill(ready: thread.loaded && thread.connected && thread.historyVisibilityReady && isVisible && phase == .active,
                                    generation: thread.historyGapGeneration, maskVersion: thread.messageDeletions.maskVersion)) {
            // Do not delay the newest reply or tie pagination to typing and sending.
            // Before the history shows, there is nothing to find the reader's place in.
            guard thread.loaded, thread.connected, thread.historyVisibilityReady, isVisible, phase == .active else { return }
            await findPlace()
            guard thread.older != nil else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, !thread.paging, thread.needsOpeningHistory else { return }
            await loadEarlier(asked: false, filling: true)
        }
    }

    /// A non-touch scroll (scroll bar, key or VoiceOver) takes over from following, or returns to it at the end.
    private func handleUnsolicitedScroll(_ origin: OCTranscriptOrigin) {
        let height = origin.viewport
        guard height > 0 else { return }
        let end = origin.content - height
        thread.keepCurrentTranscriptPosition()
        let realEnd = layout.foldPage.map { max(0, $0.size.height - height) } ?? end
        if suggestionTail != nil, origin.top <= realEnd + 1 || origin.top >= end - 2 {
            suggestionTail = nil
            refreshSuggestionTailPadding()
        }
        layout.stopTap()
        // Empty space that only keeps the text in place isn't part of the conversation.
        let last = suggestionTail == nil && unpaddedHeight != nil ? min(end, realEnd) : end
        if !layout.part.hidesBelow, origin.top >= last - 2 {
            guard !followsEnd else { return }
            leaveLine()
            follow = true
            clearReplyLead()
            self.viewport.revision &+= 1
            return
        }
        if follow {
            follow = false
            clearReplyLead()
        }
        stay()
        scheduleEarlierLook()
    }

    /// Only look after a non-touch scroll has arrived at the top. An idle
    /// status-bar glide can otherwise be stopped by prepending rows mid-flight.
    private func scheduleEarlierLook() {
        guard layout.top <= 2, layout.earlierLook == nil, layout.part.hidesAbove || thread.older != nil else { return }
        layout.earlierLook = Task {
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil, !Task.isCancelled else { return }
            layout.earlierLook = nil
            guard layout.top <= 2, layout.scrollPhase == .idle, !reading, !layout.isSettling else { return }
            loadEarlierNearTop()
        }
    }

    private func alignTranscript() async {
        await Task.yield()
        guard !Task.isCancelled, phase == .active else { return }
        align()
    }

    /// `atOnce` is for a page that got another width. The end must not be seen anywhere else first.
    private func align(atOnce: Bool = false) {
        guard foldMotion == nil, !reading, isVisible, let current = layout.current, current.viewport > 0 else { return }
        // It comes back further up, and its end isn't laid out.
        if follow, layout.part.hidesBelow { return }
        let newestReply = layout.leadingBounds
        let resized = layout.resizingQuestion
        layout.resizingQuestion = nil
        if let resized, !focused, !typesInCard, !dictating,
           let place = resizedQuestionOffset(resized, in: current) {
            layout.card = resized
            if thread.readingPlace == nil { layout.paused = true }
            // Turning back returns to the reader's own place, not to this one.
            stay(at: place, chosen: false)
            follow = false
            if abs(place - layout.heading) > 1 { scroll(to: place) }
            return
        }
        guard follow else { return }
        // Never go to the end for one frame while waiting to learn where the reply starts.
        guard layout.leadingReply == nil || newestReply != nil else { return }
        if atOnce, layout.awaitsReply { return }
        layout.awaitsReply = false
        let end = current.followingOffset(newestReply: nil)
        let target = current.followingOffset(newestReply: newestReply)
        let limited = target < end - 1
        // The page isn't where it was put, and nothing is moving it, so a scroll went unnoticed. Never take it back.
        if limited, viewport.atReplyStart, !atOnce, .now >= layout.turning, !layout.isSettling,
           layout.heading == layout.top, layout.top - target > 1 {
            keepReplyStart()
            return clearReplyLead()
        }
        layout.showsWhole(newestReply.map { $0.height <= current.viewport } == true ? layout.leadingReply : nil)
        if viewport.atReplyStart != limited { viewport.atReplyStart = limited }
        if limited { thread.transcriptEndMessage = nil } else { rememberTranscriptEnd() }
        if layout.placed || thread.readingPlace == nil {
            // The first line of a long reply is a place to come back to. The end is wherever it is then.
            thread.readingPlace = !limited ? nil : layout.rows.line(at: target, viewport: current.viewport, width: current.width)
            layout.placed = layout.placed || limited
        }
        if viewport.measuringArrival { viewport.measuringArrival = false }
        if layout.freshArrival {
            layout.freshArrival = false
            layout.arrivalMotionUntil = ContinuousClock.now.advanced(by: .milliseconds(280))
        }
        guard abs(target - (atOnce || !layout.glides ? layout.heading : layout.top)) > 1 else {
            // The scroll view can miss a move that came together with another change. By now it would have been made.
            if !atOnce, !layout.glides, abs(target - layout.top) > 1 { scroll(to: target) }
            return
        }
        // Judge a new reply as an arrival, not by how far its already laid-out body moved the end.
        let arriving = layout.arrivalMotionUntil.map { ContinuousClock.now < $0 } == true
        let glides = !atOnce && .now >= layout.turning && !reduceMotion && !current.pastEnd && viewport.returningToEndAfter == nil &&
            (arriving || thread.working && (current.nearBottom || newestReply != nil))
        scroll(to: target, animation: glides ? .smooth(duration: 0.28) : nil)
    }

    // Retain the marker while the server acknowledges a visible reply.
    // A new message sent in this view starts a new part of the conversation.
    private func captureUnread(shown: Set<String>) {
        guard waitingForHistory, phase == .active, isVisible, thread.loaded,
              !thread.timelineRows.isEmpty else { return }
        if let left = revisionsAtLeave {
            guard thread.snapshotRevision != left.rows, thread.freshSessionRevision != left.session else { return }
        } else if workspace.isAwaitingSessionRefresh(thread.id) { return }
        if let last = thread.timelineRows.last, OCUnreadDivider.ends(with: last, leftAfter: leftAfter, awaited: &awaitsReply) {
            waitingForHistory = false
            revisionsAtLeave = nil
            unreadStart = nil
            return
        }
        guard let idle = thread.session.raw["time"]["idle"].int, idle != arrivalIdle else {
            // Nothing new happened since leaving, so no line is due.
            waitingForHistory = false
            revisionsAtLeave = nil
            unreadStart = nil
            return
        }
        unreadStart = OCUnreadDivider.boundary(session: thread.session, messages: thread.transcriptRows,
                                               shown: shown, quietTurns: thread.quietTurns)
        waitingForHistory = false
        revisionsAtLeave = nil
    }

    private func accept(_ action: OCReplyFollowUp, message: OCMessage) {
        guard isVisible, !importing, workspace.isOpen(thread.id), workspace.isOnline,
              thread.connected, thread.error == nil, !workspace.starts.offered(by: message.id),
              thread.replyFollowUpsByMessage()[message.id]?.contains(action) == true else { return }
        focused = false
        switch action.kind {
        case .task:
            guard let proposal = OCProposedTask(reply: action, to: message, in: thread.session) else { return }
            openSuggestionPosition(proposal, animation: nil) {
                workspace.proposals.show(proposal, in: .reply)
            }
        case .chat:
            waitingForHistory = false
            revisionsAtLeave = nil
            unreadStart = nil
            latest()
            Task {
                guard workspace.isOpen(thread.id) else { return }
                await thread.sendReplyFollowUp(action, messageID: message.id)
                await workspace.refresh()
            }
        }
    }

    private var replyingToTask: Bool { thread.session.parentID != nil || workspace.taskVisit?.item.id == thread.id }

    func composerPrompt(in room: OCWindowRoom?) -> String {
        if thread.composer.visitorFeedback != nil { return String(localized: "Add a note for the chat") }
        if thread.forms.contains(where: OCSessionClient.isAgentQuestion) { return String(localized: "Or answer in words") }
        guard replyingToTask else { return String(localized: "Message") }
        // Where a task can sit beside the main chat there are two message boxes, so a worker's says who it writes to.
        return thread.session.parentID != nil && room?.hasSideRoom == true
            ? String(localized: "Message this task") : String(localized: "Add a reply")
    }

    private var hasSendAction: Bool {
        app.makeVoicePeer == nil || !thread.composer.isEmpty || dictating || importing
    }

    // Dictation edits the current draft.
    private var dictationButton: some View {
        OCDictationButton(api: workspace.api, directory: thread.directory, dictation: thread.dictation,
                          context: thread.id, enabled: isVisible && workspace.voice?.hasMicrophone != true &&
                          !importing && !filePicker && !photoPicker && app.sheet == nil,
                          visible: isVisible, destination: dictationDestination,
                          canStart: { !workspace.editorHoldsMicrophone }, quietStops: true, onStart: {
            workspace.dictate(into: dictationDestination, in: thread)
        })
            .accessibilityIdentifier("conversation.dictation")
            .modifier(OCMutesLiveVoice(call: workspace.voice))
    }

    private var speaking: Bool { workspace.voice?.isOn == true }

    private func microphoneBar(chat: OCThread?) -> OCMicrophoneBar {
        OCMicrophoneBar(workspace: workspace, chat: chat?.session.archivedAt == nil ? chat : nil,
                        openDraft: { app.openSpokenDraft(split: split, room: room) },
                        openVoice: { app.openVoice(split: split, room: room) },
                        openConnections: { app.openConnections(in: room) })
    }

    private var dictationOffComposer: Bool {
        guard let draft = workspace.spokenDraft else { return false }
        return draft.dictation === thread.dictation && draft.state != nil
    }

    private var voiceButton: some View {
        OCLiveButton(call: workspace.voice, enabled: isVisible) { startLive() }
    }

    private var dictationDestination: OCDictation.Destination { workspace.dictationDestination(in: thread) }

    private func startLive() {
        guard !dictating, isVisible, phase == .active, let peer = app.makeVoicePeer else { return }
        workspace.startVoice(in: thread, makePeer: peer)
    }

    private var addButton: some View {
        Button { panel.open = true } label: {
            Image(systemName:"plus").font(.title3).ocIconSize().frame(width:44,height:44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(palette.ink)
        .accessibilityLabel("Add and options").accessibilityIdentifier("conversation.add")
        .background {
            OCSessionModelPicker(api: workspace.api, thread: thread, onChange: { [weak workspace] in workspace?.acceptSession($0) },
                                 composer: panel, menu: composerMenu)
        }
    }

    private var composerMenu: OCComposerMenu {
        OCComposerMenu(canAttach: !importing && !thread.dictation.sending,
                       canCatchUp: replyingToTask ? nil : thread.canAskForCatchUp,
                       canOpenTerminal: !thread.directory.isEmpty, scheme: forcedScheme) { action in
            afterPanel = action
            panel.open = false
        } closed: {
            guard let action = afterPanel else { return }
            afterPanel = nil
            run(action)
        }
    }

    private func run(_ action: OCComposerPanel.Action) {
        guard isVisible else { return }
        switch action {
        case .photos: photoPicker = true
        case .files: filePicker = true
        case .commands: app.present(.commands, in: thread)
        case .catchUp: Task { await thread.askForCatchUp() }
        case .projectFiles: app.present(.files, in: thread)
        case .terminal: app.present(.terminal, in: thread, room: room)
        }
    }

    private var hasMessageField: Bool {
        !typesInCard && thread.session.archivedAt == nil && !thread.draftReadFailed
    }

    /// The keyboard, an attached file and large text all leave less room for the message.
    private func fitMessage() {
        guard layout.height > 0, layout.composer > 0 else { return }
        let hasField = hasMessageField
        if hasField, layout.messageType != type || layout.message <= 0 { return }
        if !hasExtras { layout.extras = 0; layout.extrasShown = 0 }
        // Without a message field (an archived chat, or one whose draft could not be read), notices get the room.
        let fieldLines = hasField ? messageLine : 0
        let messageHeight = hasField ? layout.message : 0
        let free = layout.height - layout.header - (layout.composer - messageHeight - layout.extrasShown - layout.noticesShown)
        let notices = OCComposerLayout.extrasLimit(room: free - min(layout.extras, 60), content: layout.notices, line: fieldLines) ?? layout.notices
        if fittedComposer.noticesHeight != notices { fittedComposer.noticesHeight = notices }
        let both = free - layout.noticesShown
        // A row of pictures is never cut through.
        let limit = OCComposerLayout.extrasLimit(room: both, content: layout.extras, line: fieldLines,
                                                 least: hasAttachments ? OCComposerTile.side + OCComposerTile.gap : 60)
        if fittedComposer.extrasLimit != limit { fittedComposer.extrasLimit = limit }
        guard hasField else { return }
        let room = layout.height - layout.header - (layout.composer - layout.message)
        let lines = OCComposerLayout.lines(room: room, line: messageLine)
        if fittedComposer.lines != lines { fittedComposer.lines = lines }
    }

    private var messageField: some View {
        let fieldType = type
        let prompt = composerPrompt(in: room)
        return TextField(prompt, text: Binding(get: { thread.composer.text }, set: { words in
            guard canUseComposer else { return }
            if words != thread.composer.text { thread.pressedComposerKey() }
            thread.composer.text = words
        }),
                  prompt:palette.composerPrompt(prompt), axis:.vertical)
            .focused($focused).lineLimit(1...fittedComposer.lines).textFieldStyle(.plain)
            .disabled(!canUseComposer)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.setMessage($0, type: fieldType); fitMessage() }
            .onDisappear { layout.clearMessage(type: fieldType); fitMessage() }
            // Before the paste view goes behind the field, which would get the name too.
            .accessibilityIdentifier("conversation.composer")
            .padding(.vertical,7)
            .ocPasteFiles(focused:focused, long: { text in
                thread.composer.paste(text)
                thread.flushDraft()
            }, begin: { thread.beginPastedAttachment() }) { attachPasted($0) }
            .ocShowsNewestWords(of: thread.dictation)
            .frame(minHeight:44)
            .onSubmit { submit() }
            .ocShiftReturn()
            // A field keeps the height it had at the old text size until something is typed.
            .id(fieldType)
    }

    /// The last place in the row: Stop while OpenCode works, Send once there is something to send, otherwise live voice.
    /// While it is on, live voice stays before the others, so it can always be ended.
    @ViewBuilder private var sendControls: some View {
        let stops = thread.working && thread.composer.isEmpty && !dictating && !importing
        dictationButton
        if speaking || !(stops || hasSendAction) { voiceButton }
        if stops {
            Button { Task { await thread.stop() } } label: { sendMark("stop.fill") }
                .buttonStyle(.plain).accessibilityLabel("Stop")
        } else if hasSendAction {
            Button { submit() } label: { sendMark("arrow.up") }
                .buttonStyle(.plain).disabled(!canSubmit)
                .opacity(canSubmit ? 1 : 0.45)
                .accessibilityLabel(thread.dictation.sending ? "Waiting to send" : "Send")
                .accessibilityHint(dictating && !thread.dictation.sending ? "Finishes dictation, then sends." : "")
                .accessibilityIdentifier("conversation.send")
                // With two conversations side by side, the keys belong to the one being written in.
                .keyboardShortcut(canUseComposer && (focused || workspace.shownOrigin == nil)
                                  ? KeyboardShortcut(.return, modifiers: .command) : nil)
        }
    }

    @ViewBuilder private var conversationNotice: some View {
        let permission = workspace.permissionNotice
        if let notice = permission ?? workspace.repositoryNotices[thread.id] {
            Button {
                if permission != nil { workspace.permissionNotice = nil }
                else { workspace.repositoryNotices[thread.id] = nil }
            } label: {
                Label(notice,systemImage:"xmark").font(.footnote).multilineTextAlignment(.leading)
                    .padding(.horizontal,9).padding(.top,5)
            }
            .buttonStyle(.plain).foregroundStyle(palette.warn)
            .accessibilityHint("Dismisses this message")
            .accessibilityIdentifier("conversation.permissionNotice")
        }
    }

    private var hasNotices: Bool {
        thread.draftSaveNotice != nil || thread.attachmentError != nil || thread.error != nil || workspace.error != nil
            || app.otherDraftSaveNotice(than: thread) != nil
            || (thread.older != nil && thread.olderError != nil)
            || workspace.permissionNotice != nil || workspace.repositoryNotices[thread.id] != nil
            || (isVisible && thread.artifactDraftNotice != nil) || thread.pendingDelivery?.isCommand == true
            || thread.waitingDeliveries.contains(where: \.isCommand)
            || thread.dictation.isSlow || thread.dictation.sending
            || thread.showsKeptDictationBar
            || (isVisible && (thread.messageDeletions.undo != nil || thread.messageDeletions.issue != nil))
    }

    /// What went wrong and what is still on its way, above the message.
    private var notices: some View {
        let draftNotice = thread.draftSaveNotice
        let otherDraftNotice = app.otherDraftSaveNotice(than: thread)
        let attachment = thread.attachmentError
        let error = thread.error ?? workspace.error
        let earlierError = thread.older == nil ? nil : thread.olderError
        return VStack(alignment:.leading,spacing:8) {
            if let message = draftNotice ?? otherDraftNotice ?? attachment?.message ?? error ?? earlierError {
                Button {
                    if draftNotice != nil {
                        thread.retryDraft()
                        return
                    }
                    if otherDraftNotice != nil {
                        OCDraftWriter.retryFailed()
                        return
                    }
                    if let attachment {
                        thread.dismissAttachmentError()
                        switch attachment.source {
                        case .files: filePicker = true
                        case .photos: photoPicker = true
                        case .paste: break
                        }
                        return
                    }
                    if error == nil {
                        Task { await loadEarlier(asked: false) }
                        return
                    }
                    if error == thread.reactionProblem {
                        thread.dismissReactionProblem()
                        return
                    }
                    reconnecting = true
                    Task {
                        async let shown: Void? = try? Task.sleep(for:.seconds(1))
                        #if os(iOS)
                        await refreshChatForRequest()
                        #else
                        await workspace.synchronize(chat: thread)
                        #endif
                        _ = await shown
                        reconnecting = false
                    }
                } label: {
                    let row = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:6)) : AnyLayout(HStackLayout(spacing:10))
                    row {
                        Text(verbatim:message).font(.subheadline).foregroundStyle(palette.ink)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal:false,vertical:true)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        Group {
                            if draftNotice != nil {
                                Text("Retry draft")
                            } else if otherDraftNotice != nil {
                                Text("Retry saves")
                            } else if let attachment {
                                Text(attachment.source == .paste ? "Dismiss" : "Choose again")
                            } else if let error, error == thread.reactionProblem {
                                Text("Dismiss")
                            } else {
                                // Both words hold their space, so the message doesn't wrap again while trying.
                                ZStack(alignment:type.isAccessibilitySize ? .leading : .trailing) {
                                    Text("Retry").opacity(reconnecting ? 0 : 1).accessibilityHidden(reconnecting)
                                    Text("Trying…").opacity(reconnecting ? 1 : 0).accessibilityHidden(!reconnecting)
                                }
                            }
                        }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.accentInk)
                    }
                    .padding(.horizontal,12).padding(.vertical,9).frame(minHeight:44)
                    .background(palette.subtle,in:RoundedRectangle(cornerRadius:17))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(draftNotice == nil && otherDraftNotice == nil && (attachment == nil ? reconnecting : importing))
                .accessibilityIdentifier("conversation.error")
                if thread.draftReadFailed {
                    Button("Start fresh") { thread.startFreshDraft() }
                        .buttonStyle(.plain)
                        .font(.subheadline).foregroundStyle(palette.accentInk)
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .accessibilityHint("Keeps a copy of the unreadable draft before opening an empty message box.")
                        .accessibilityIdentifier("conversation.startFreshDraft")
                }
            }
            conversationNotice
            if isVisible { OCMessageDeletionNotice(thread: thread) }
            if isVisible, let notice = thread.artifactDraftNotice {
                Label(notice, systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(palette.muted)
                    .padding(.horizontal, 9).padding(.top, 5)
                    .task {
                        AccessibilityNotification.Announcement(notice).post()
                        try? await Task.sleep(for: .seconds(5))
                        if !Task.isCancelled { thread.clearArtifactDraftNotice() }
                    }
            }
            if let pending = thread.pendingDelivery, pending.isCommand {
                deliveryStatus(pending, showsWords: true)
            }
            let commands = thread.waitingDeliveries.filter(\.isCommand)
            if !commands.isEmpty {
                OCWaitingMessages(messages: commands,
                                  send: thread.canSendWaiting && thread.waitingDeliveries.first?.isCommand == true ? { thread.sendWaiting() } : nil)
            }
            if thread.dictation.isSlow || thread.dictation.sending {
                OCSlowDictation(sending: thread.dictation.sending).padding(.horizontal, 9).padding(.top, 5)
            }
            if thread.showsKeptDictationBar {
                OCDictationKeptBar(dictation: thread.dictation, enabled: isVisible, retry: {
                    guard isVisible, !workspace.editorHoldsMicrophone else { return }
                    thread.dictation.retry()
                    if thread.dictation.busy { workspace.dictate(into: dictationDestination, in: thread) }
                })
                .padding(.horizontal, 9).padding(.top, 5)
            }
        }
    }

    private func deliveryStatus(_ pending: OCOutgoing, showsWords: Bool) -> some View {
        let retrying = thread.showsDeliveryRetry
        return OCUnsentMessage(pending: pending, sending: thread.awaitingReceipt && !retrying, slow: thread.sending && slowSend,
                        retrying: retrying, manualSend: thread.requiresManualSend, problem: thread.deliveryStatusReason,
                        retry: !retrying && thread.canRestoreUnsent && !pending.isCommand ? { Task { await thread.retry(messageID: pending.id) } } : nil,
                        stop: thread.canStopTrying ? { Task { await thread.stopTrying(messageID: pending.id) } } : nil,
                        edit: thread.canEditUnsent ? { thread.restoreUnsent(messageID: pending.id) } : nil,
                        showsWords: showsWords, announcesFailure: !showsWords && isVisible && phase == .active)
        .task(id: thread.sending) {
            slowSend = false
            guard thread.sending, (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            slowSend = true
        }
    }

    private var composer: some View {
        let waiting = !decisions.isEmpty || privateCards
        return VStack(alignment:.leading,spacing:8) {
            if type.isAccessibilitySize, hasNotices {
                // At these sizes a problem and what to do about it can be taller than the screen. The message stays in reach.
                ScrollView(.vertical) {
                    notices.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.notices = $0; fitMessage() }
                }
                .scrollBounceBehavior(.basedOnSize).scrollIndicatorsFlash(onAppear: true)
                .frame(height: fittedComposer.noticesHeight).clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.noticesShown = $0; fitMessage() }
                .onDisappear { layout.notices = 0; layout.noticesShown = 0; fitMessage() }
            } else if hasNotices {
                notices
            }
            if hasExtras {
                Group {
                    if let extrasLimit = fittedComposer.extrasLimit {
                        ScrollView(.vertical) { extras }.frame(height: extrasLimit)
                    } else {
                        extras
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.extrasShown = $0; fitMessage() }
                // The message brings its own space above the words, which is enough under a row of pictures.
                .padding(.bottom, hasAttachments ? -6 : 0)
            }
            if thread.session.archivedAt != nil {
                Button("Restore conversation") {
                    Task {
                        do {
                            try await workspace.update(thread.session, fields:["archived":false])
                        } catch { thread.error = OCServerSelection.explain(error) }
                    }
                }
            } else if !thread.draftReadFailed {
                OCComposerLayout(alwaysStacked: type.isAccessibilitySize, compactEditing: compactEditing && focused) {
                    addButton
                    messageField
                    HStack(spacing:4) { sendControls }
                }
            }
        }
        .padding(.horizontal,type.isAccessibilitySize ? 10 : 5)
        .padding(.vertical, compactEditing ? 0 : type.isAccessibilitySize ? 7 : 5)
        .background(palette.surface, in:RoundedRectangle(cornerRadius:27, style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:27).strokeBorder(palette.border,lineWidth:0.7))
        .shadow(color:Color.black.opacity(0.06),radius:14,y:3)
        #if os(iOS)
        // A long message can cover the conversation, so a swipe down on the box closes the keyboard too.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { swipe in
            guard focused, OCKeyboardSwipe.closes(swipe.translation), !OCKeyboardSwipe.textScrolls else { return }
            focused = false
        })
        #endif
        .modifier(OCAbove(bar: microphoneBar(chat: thread)))
        .overlay(alignment: .top) {
            if waiting, cardsInView.isEmpty, viewport.nearBottom == false || hasSuggestionTailPadding { needsYouButton.offset(y: -52) }
        }
        .overlay(alignment: .topTrailing) {
            if !waiting, (!follow && (viewport.departure.clipped || hasSuggestionTailPadding)) || (viewport.nearBottom == false && (newReply.waits || viewport.departure.wentAway)) {
                latestButton.offset(y: -50)
            }
        }
        .padding(.horizontal, replyingToTask && !split && !type.isAccessibilitySize ? 24 : 14)
        .padding(.bottom, compactEditing ? 0 : 10)
        .frame(maxWidth:760).frame(maxWidth:.infinity)
        .background {
            // Fade the transcript out before the input so text never shows
            // behind it or in the gap above the dock.
            VStack(spacing:0) {
                LinearGradient(colors:[palette.background.opacity(0),palette.background],startPoint:.top,endPoint:.bottom)
                    .frame(height:28)
                palette.background
            }
            .padding(.top, compactEditing ? 0 : -20)
            .ignoresSafeArea(edges:.bottom)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    /// Shown while the request is out of view. The card itself holds the question.
    private var needsYouButton: some View {
        Button(action: returnToLatest) {
            HStack(spacing: 7) {
                Circle().fill(palette.accent).frame(width: 8, height: 8).accessibilityHidden(true)
                Text("Needs you").lineLimit(1)
                Image(systemName: "arrow.down").font(.footnote.weight(.semibold)).accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold)).ocIconSize()
            .padding(.horizontal, 15).frame(height: 38)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7))
            .frame(minHeight: 44).contentShape(Capsule())
        }
        .buttonStyle(.plain).foregroundStyle(palette.ink)
        .accessibilityHint("Shows the request")
        .accessibilityIdentifier("conversation.needsYou")
        .ocWatchBounds(.latest, in: thread.id, when: isVisible)
    }

    private var latestButton: some View {
        let unread = newReply.waits
        return Button {
            returnToLatest()
        } label: {
            Image(systemName:"arrow.down").font(.subheadline.weight(.semibold))
                .ocIconSize().frame(width:36,height:36)
                .background(unread ? palette.primaryButtonBackground : palette.surface, in: Circle())
                .overlay(Circle().strokeBorder(unread ? Color.clear : palette.border, lineWidth: 0.7))
                .overlay(alignment:.topTrailing) {
                    if unread {
                        Circle().fill(palette.accent).frame(width:10,height:10)
                            .padding(2).background(palette.background,in:Circle())
                            .offset(x:2,y:-2)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width:44,height:44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(unread ? palette.primaryButtonForeground : palette.muted)
        .accessibilityLabel(unread ? "New message" : "Latest message")
        .accessibilityIdentifier("conversation.latest")
        .ocWatchBounds(.latest, in: thread.id, when: isVisible)
    }

    private var hasAttachments: Bool {
        !thread.composer.files.isEmpty || thread.composer.pastes != nil || importing
    }

    private var hasExtras: Bool {
        thread.composer.replyTo != nil || thread.composer.editing != nil || thread.composer.visitorFeedback != nil || hasAttachments
    }

    /// What goes with the message: the quote it answers, and its pastes and files.
    private var extras: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let editing = thread.composer.editing {
                editingLine(files: editing.kept.count)
            } else if let visitor = thread.composer.visitorFeedback {
                HStack(alignment: .top, spacing: 6) {
                    DisclosureGroup {
                        OCVisitorQuoteCard(batch: visitor, showsBatchNote: false).padding(.top, 8)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: visitor.title).font(.subheadline.weight(.semibold))
                            Text("Draft · Suggest changes only").font(.caption).foregroundStyle(palette.muted)
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("conversation.visitor-feedback.preview")
                    Button {
                        thread.removeVisitorFeedback()
                    } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(dictating)
                    .accessibilityLabel("Remove the visitor comments")
                    .accessibilityIdentifier("conversation.visitor-feedback.remove")
                }
                .padding(.leading, 10)
            } else if let reply = thread.composer.replyTo {
                HStack(spacing: 2) {
                    OCReplyQuote(reply: reply, ink: palette.ink, bar: palette.accent,
                                 lines: type.isAccessibilitySize ? 1 : 2, announces: true)
                    Spacer(minLength: 0)
                    Button {
                        thread.removeQuote()
                    } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                            .ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove the quoted message")
                    .accessibilityIdentifier("conversation.quote.remove")
                }
                .padding(.leading, 10).padding(.top, 5)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("conversation.quote")
            }
            if hasAttachments { attachments }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.extras = $0; fitMessage() }
    }

    /// The original's files go along. They aren't among the new ones, which can still be taken out.
    private func editingLine(files: Int) -> some View {
        HStack(spacing: 2) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(palette.accent).frame(width: 3, height: 18)
                Text("Editing").font(.footnote.weight(.semibold))
                if files > 0 {
                    Label("\(files)", systemImage: "paperclip").labelStyle(.titleAndIcon).font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityLabel(files == 1 ? "With its attachment" : "With its \(files) attachments")
                }
            }
            .foregroundStyle(palette.ink)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(action: thread.cancelEdit) {
                Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                    .ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(dictating || importing)
            .accessibilityLabel("Cancel editing")
            .accessibilityIdentifier("conversation.edit.cancel")
        }
        .padding(.leading, 10).padding(.top, 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.edit")
    }

    private var attachments: some View {
        ScrollView(.horizontal,showsIndicators:false) {
            // Each tile brings the gap after it, which its remove button reaches into. Bottoms line up beside a paste.
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(thread.composer.pastes ?? []) { paste in
                    OCPastedBlock(paste: paste, remove: { removePaste(paste) }) { open(paste) }
                }
                ForEach(thread.composer.files) { file in
                    OCComposerAttachmentPreviewLoader(file: file) { preview in
                        OCComposerAttachment(file: file, preview: preview, open: { open(file) },
                                             remove: { thread.removeFile(file.id) }) {
                            transcriptStatus(file)
                        }
                    }
                }
                if importing {
                    ProgressView().controlSize(.small).accessibilityLabel(Text("Adding attachment"))
                        .frame(width: OCComposerTile.side, height: OCComposerTile.side)
                        .background(palette.subtle, in: OCComposerTile.shape)
                        .padding(.top, OCComposerTile.gap).padding(.trailing, OCComposerTile.gap)
                }
            }
            // As far from the side of the box as from its top.
            .padding(.leading, OCComposerTile.gap)
        }
    }

    private func removePaste(_ paste: OCPastedText) {
        thread.composer.removePaste(paste.id)
        thread.flushDraft()
    }

    private func open(_ paste: OCPastedText) {
        messagePanel = .pasted(.init(text: paste, insert: {
            guard canUseComposer else { return }
            thread.composer.insertPaste(paste.id)
            thread.flushDraft()
            focused = true
        }, remove: { removePaste(paste) }))
    }

    /// Looks at a file before it is sent, in the same preview it gets afterwards.
    private func open(_ file: OCComposeFile) {
        guard let item = OCMessageAttachment(id: file.id.uuidString, raw: [
            "name": .string(file.name), "mime": .string(file.mime), "data": .string(file.data.base64EncodedString())
        ]) else { return }
        messagePanel = .attachment(item)
    }

    @ViewBuilder private func transcriptStatus(_ file: OCComposeFile) -> some View {
        if thread.transcribing.contains(file.id) {
            Text("Transcribing…").foregroundStyle(palette.muted)
        } else if let transcript = file.transcript {
            Text(transcript.isEmpty ? "No speech found" : "Transcript included").foregroundStyle(palette.muted)
        } else {
            Button { thread.transcribe(file.id) } label: {
                Text("Transcribe again").frame(height: OCComposerTile.side / 2, alignment: .top).contentShape(Rectangle())
            }
                .buttonStyle(.plain).foregroundStyle(palette.accentInk)
                .accessibilityHint("The model can’t hear this recording without a transcript")
        }
    }

    private func sendMark(_ symbol:String) -> some View {
        Image(systemName:symbol).font(.body.bold()).ocIconSize().frame(width:40,height:40)
            .foregroundStyle(palette.primaryButtonForeground)
            .background(palette.primaryButtonBackground,in:Circle())
            .frame(width:44,height:44).contentShape(Circle())
    }

    private func submit() {
        guard canUseComposer else { return }
        thread.dictation.discardQuietTake()
        guard canSubmit else { return }
        OCTap.light()
        waitingForHistory = false
        revisionsAtLeave = nil
        unreadStart = nil
        #if os(iOS)
        focused = false
        #endif
        latest()
        if dictating { return thread.dictation.send() }
        let submission = thread.submitDraft()
        guard submission.saved else { return }
        Task {
            await submission.delivery?.value
            await workspace.refresh()
        }
    }

    private func loadFiles(_ urls: [URL]) {
        thread.beginAttachment()
        Task {
            defer { thread.finishAttachment() }
            do {
                let files = try await Task.detached(priority: .userInitiated) {
                    try urls.map(OCAttachmentImport.pickedFile)
                }.value
                thread.attach(files)
            } catch { thread.failAttachment(error, from: .files) }
        }
    }

    private func attachPasted(_ pasted: Result<[OCComposeFile], Error>?) {
        guard let pasted else { return thread.finishAttachment() }
        Task {
            defer { thread.finishAttachment() }
            do {
                let first = thread.composer.files.count + 1
                let files = try await Task.detached(priority: .userInitiated) {
                    try pasted.get().enumerated().map { offset, file in
                        file.mime.hasPrefix("image/") ? try OCAttachmentImport.photo(file.data, index: first + offset) : file
                    }
                }.value
                thread.attach(files)
            } catch { thread.failAttachment(error, from: .paste) }
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        thread.beginAttachment()
        photos = []
        Task {
            defer { thread.finishAttachment() }
            for item in items {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw OCError("The photo picker did not provide image data.")
                    }
                    let index = thread.composer.files.count + 1
                    let photo = try await Task.detached(priority: .userInitiated) {
                        try OCAttachmentImport.photo(data, index: index)
                    }.value
                    thread.attach([photo])
                } catch { thread.failAttachment(error, from: .photos) }
            }
        }
    }
}

enum OCAttachmentImport {
    /// A photo chosen as a file is treated like one from the photo library. Any other file keeps its exact bytes,
    /// and so does a picture without a location that isn't HEIC, such as a drawing or a scan.
    static func pickedFile(_ url: URL) throws -> OCComposeFile {
        let original = try file(url)
        // The contents decide, because a photo can have a missing or wrong extension.
        guard let source = CGImageSourceCreateWithData(original.data as CFData, nil), let type = imageType(source),
              type.conforms(to: .heic) || type.conforms(to: .heif) || hasLocation(source) else { return original }
        return try photo(original.data, name: original.name)
    }

    static func file(_ url: URL) throws -> OCComposeFile {
        let authorized = url.startAccessingSecurityScopedResource()
        defer { if authorized { url.stopAccessingSecurityScopedResource() } }
        let stat = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard stat.isRegularFile == true else { throw OCError("Choose a regular file to attach.") }
        if let size = stat.fileSize { try checkSize(size) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(256 * 1024, OCPromptFile.maximumBytes + 1 - data.count)),
              !chunk.isEmpty {
            data.append(chunk)
            try checkSize(data.count)
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return OCComposeFile(name: url.lastPathComponent, mime: mime, data: data)
    }

    /// A photo leaves without the place it was taken, in a format every model
    /// reads. A picture that already meets both keeps its exact bytes.
    static func photo(_ data: Data, index: Int, maximumPixels: Int = 4_096) throws -> OCComposeFile {
        try photo(data, name: "Photo \(index)", maximumPixels: maximumPixels)
    }

    private static func photo(_ data: Data, name: String, maximumPixels: Int = 4_096) throws -> OCComposeFile {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = imageType(source) else {
            throw OCError("Couldn’t identify the selected photo’s format.")
        }
        let common: [UTType] = [.jpeg, .png, .gif, .webP]
        if common.contains(type), !hasLocation(source) {
            try checkSize(data.count)
            return try named(data, type, name)
        }
        guard CGImageSourceGetCount(source) <= 1 else {
            throw OCError("This file has multiple images. Attach them separately.")
        }
        // Decoding applies the photo's rotation. Writing only the pixels drops
        // the location and every other camera detail.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixels
        ]
        let target: UTType = type == .png ? .png : .jpeg
        let output = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let writer = CGImageDestinationCreateWithData(output, target.identifier as CFString, 1, nil) else {
            throw OCError("Couldn’t prepare the selected photo.")
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw OCError("Couldn’t prepare the selected photo.") }
        try checkSize(output.length)
        return try named(output as Data, target, name)
    }

    private static func hasLocation(_ source: CGImageSource) -> Bool {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyGPSDictionary] != nil
    }

    private static func imageType(_ source: CGImageSource) -> UTType? {
        guard let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              type.conforms(to: .image) else { return nil }
        return type
    }

    private static func named(_ data: Data, _ type: UTType, _ name: String) throws -> OCComposeFile {
        guard let mime = type.preferredMIMEType, let ext = type.preferredFilenameExtension else {
            throw OCError("Couldn’t identify the selected photo’s format.")
        }
        let filename = name as NSString
        let matching = UTType(filenameExtension: filename.pathExtension) == type
        return OCComposeFile(name: matching ? name : "\(filename.deletingPathExtension).\(ext)", mime: mime, data: data)
    }

    private static func checkSize(_ bytes: Int) throws {
        guard bytes <= OCPromptFile.maximumBytes else { throw OCError("OpenCode accepts files up to 20 MiB.") }
    }
}

extension OCValue {
    var selfID: String { self["id"].string ?? "" }
}

private struct OCComposerAttachmentPreviewLoader<Content: View>: View {
    let file: OCComposeFile
    @ViewBuilder let content: (OCComposerAttachmentPreview) -> Content
    @State private var preview: OCComposerAttachmentPreview = .loading

    var body: some View {
        content(preview)
            .task(id: file.id) {
                guard file.mime.hasPrefix("image/") else { return }
                let loaded = await OCComposerAttachmentPreview.load(file.data)
                if !Task.isCancelled { preview = loaded }
            }
    }
}

/// What goes with a message sits in one row of tiles this tall. A picture's tile is square.
enum OCComposerTile {
    static let side: CGFloat = 64
    /// Between two tiles, and how far a remove button reaches past its tile.
    static let gap: CGFloat = 8
    static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
}

struct OCComposerAttachment<Status: View>: View {
    let file: OCComposeFile
    let preview: OCComposerAttachmentPreview
    let open: () -> Void
    let remove: () -> Void
    @ViewBuilder let status: () -> Status
    @Environment(\.duetPalette) private var palette

    /// A picture that can't be drawn is shown like any other file, by its name.
    private var isPicture: Bool {
        if case .unavailable = preview { return false }
        return file.mime.hasPrefix("image/") && !file.isRecording
    }

    var body: some View {
        Group {
            if isPicture { picture } else { chip }
        }
        .ocCornerRemove(Text("Remove \(file.name)"), identifier: "attachment.remove", action: remove)
    }

    private var picture: some View {
        Button(action: open) {
            palette.subtle
                .overlay {
                    if case .thumbnail(let image) = preview {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: OCComposerTile.side, height: OCComposerTile.side)
                .clipShape(OCComposerTile.shape)
                .overlay(OCComposerTile.shape.strokeBorder(palette.border, lineWidth: 0.7))
                .contentShape(OCComposerTile.shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: file.name)).accessibilityHint("Opens the file")
    }

    private var chip: some View {
        HStack(spacing: 0) {
            if file.isRecording {
                Button(action: open) { icon.frame(height: OCComposerTile.side).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Button(action: open) {
                        name.frame(height: OCComposerTile.side / 2, alignment: .bottom).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityHint("Opens the file")
                    status().lineLimit(1).frame(height: OCComposerTile.side / 2, alignment: .top)
                }
            } else {
                Button(action: open) {
                    HStack(spacing: 0) {
                        icon
                        name
                    }
                    .frame(height: OCComposerTile.side).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityHint("Opens the file")
            }
        }
        // The name stays out from under the remove button.
        .padding(.leading, 10).padding(.trailing, 36)
        .font(.footnote).foregroundStyle(palette.ink).ocIconSize()
        .background(palette.subtle, in: OCComposerTile.shape)
        .overlay(OCComposerTile.shape.strokeBorder(palette.border, lineWidth: 0.7))
    }

    private var name: some View {
        OCAtMostWide(width: 160) { Text(verbatim: file.name).lineLimit(1).truncationMode(.middle) }
    }

    private var icon: some View {
        Image(systemName: file.isRecording ? "waveform"
            : file.mime.hasPrefix("image/") ? "photo.badge.exclamationmark" : "doc")
            .font(.title3).foregroundStyle(palette.muted)
            .frame(width: 28).padding(.trailing, 6)
            .accessibilityHidden(true)
    }
}

/// Offers its content at most this width, also in a sideways scroller, which offers no width at all.
private struct OCAtMostWide: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(.init(width: min(proposal.width ?? width, width), height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

extension View {
    /// A small remove button on a tile's top right corner. Its 44-point target stays within the tile and the gap
    /// after it, so it never covers the next one.
    func ocCornerRemove(_ label: Text, identifier: String, action: @escaping () -> Void) -> some View {
        padding(.top, OCComposerTile.gap).padding(.trailing, OCComposerTile.gap)
            .overlay(alignment: .topTrailing) {
                OCCornerRemove(label: label, identifier: identifier, action: action)
            }
    }
}

private struct OCCornerRemove: View {
    let label: Text
    let identifier: String
    let action: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.caption2.weight(.bold)).ocIconSize()
                .foregroundStyle(palette.surface)
                .frame(width: 20, height: 20)
                .background(palette.ink, in: Circle())
                // A ring keeps it apart from a picture of the same color.
                .overlay(Circle().stroke(palette.surface, lineWidth: 1.5))
                .padding(4)
                .frame(width: 44, height: 44, alignment: .topTrailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

enum OCComposerAttachmentPreview: Sendable {
    case loading, thumbnail(CGImage), unavailable

    /// Decode a thumbnail instead of loading a full-resolution attachment into the composer.
    static func load(_ data: Data) async -> Self {
        await Task.detached(priority: .utility) { () -> Self in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return .unavailable }
            // The short side fills the tile at 3x. A very long picture stays bounded.
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Double ?? 1
            let height = properties?[kCGImagePropertyPixelHeight] as? Double ?? 1
            let ratio = max(width, height) / max(1, min(width, height))
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      // Decode here, not when it is first drawn.
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: Int(min(960, (OCComposerTile.side * 3 * ratio).rounded(.up)))
                  ] as CFDictionary) else { return .unavailable }
            return .thumbnail(image)
        }.value
    }
}

/// Say so when a saved conversation is still waiting for OpenCode. A quick
/// connection finishes before this appears.
private struct OCUpdatingLabel: View {
    let suppressed: Bool
    @Environment(\.duetPalette) private var palette
    @State private var visible = false

    var body: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            Text("Updating…").font(.footnote).foregroundStyle(palette.muted)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .padding(.top, 8)
        .opacity(visible && !suppressed ? 1 : 0)
        .animation(nil, value: suppressed)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine).accessibilityHidden(!visible || suppressed)
        .accessibilityIdentifier("conversation.updating")
        .task {
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { visible = true }
        }
    }
}

/// Under a message that OpenCode hasn't read yet. When nothing runs that would read it, the owner can start it.
private struct OCWaitingNote: View {
    let showsUpNext: Bool
    let resting: Bool
    let send: () async -> Void
    /// A message just sent also waits for a moment, and needs no button.
    @State private var stuck = false
    @State private var busy = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            if stuck || showsUpNext {
                HStack(spacing: 4) {
                    Text(stuck ? "Not answered yet" : "Up next").foregroundStyle(palette.muted)
                    if stuck {
                        Button {
                            busy = true
                            Task { await send(); busy = false }
                        } label: {
                            Text("Send now").fontWeight(.semibold).foregroundStyle(palette.accentInk)
                                .padding(.leading, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(busy)
                        .accessibilityIdentifier("conversation.waiting.send")
                    }
                }
                .padding(.top, showsUpNext ? 0 : 5)
            }
        }
        .font(.caption)
        .task(id: resting) {
            stuck = false
            guard resting, (try? await Task.sleep(for: .seconds(3))) != nil else { return }
            stuck = true
        }
    }
}

private struct OCItemInView: ViewModifier {
    let id: String
    @Binding var shown: Set<String>
    var measured: ((CGRect?) -> Void)?

    func body(content: Content) -> some View {
        content
            .background {
                if let measured {
                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(OCOpenedPart.space)) } action: {
                        measured($0)
                    }
                }
            }
            .onScrollVisibilityChange(threshold: 0.1) { visible in
                if visible { shown.insert(id) } else { shown.remove(id) }
            }
            .onDisappear {
                shown.remove(id)
                measured?(nil)
            }
    }
}
