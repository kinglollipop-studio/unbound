import SwiftUI

/// Reviews visitors’ feedback in the artifact reader, not over it.
struct OCVisitorFeedback: ViewModifier {
    let workspace: OCWorkspace
    let item: OCArtifactItem
    let showChat: () -> Void
    var focus: Binding<OCVisitorFocus?> = .constant(nil)
    /// The verified comment scope a tapped alert already proved for this artifact.
    var knownScope: OCVisitorScope? = nil
    var folded = false
    var sharedSession: OCVisitorReviewSession? = nil
    @State private var localSession = OCVisitorReviewSession()
    @State private var instanceID = UUID()
    private var session: OCVisitorReviewSession { sharedSession ?? localSession }
    private var review: OCVisitorReview {
        get { session.review }
        nonmutating set { session.review = newValue }
    }
    private var showing: Bool {
        get { session.showing }
        nonmutating set { session.showing = newValue }
    }
    private var noteFocused: Bool {
        get { session.noteFocused }
        nonmutating set { session.noteFocused = newValue }
    }
    private var inspectorOpen: Bool {
        get { session.inspectorOpen }
        nonmutating set { session.inspectorOpen = newValue }
    }
    private var dismissInspector: Int {
        get { session.dismissInspector }
        nonmutating set { session.dismissInspector = newValue }
    }
    private var revealPin: Int {
        get { session.revealPin }
        nonmutating set { session.revealPin = newValue }
    }
    private var inbox: OCVisitorInbox { session.inbox }
    private var namedInbox: OCVisitorInbox { session.namedInbox }
    @State private var source = OCVisitorSource()
    @State private var reviewKey: OCVisitorReview.DictationKey?
    @State private var handoff = OCVisitorVisit()
    @State private var attempt: OCVisitorVisit?
    @State private var selectingAll: OCVisitorVisit?
    @State private var watching: Visit?
    @State private var retry = 0
    @State private var pinState = OCVisitorPinState()
    @State private var problem: String?
    @State private var moving: String?
    @State private var publicSupportsState = false
    @State private var activeReleases: (read: ReleaseRead, values: [Publication: OCVisitorCommentsAPI.ActiveRelease])?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.ocWindowRoom) private var room

    private struct Visit: Equatable {
        let server: UUID
        let artifact: OCArtifactItem.Source
    }

    private struct FocusRead: Equatable {
        let id: String?
        let ready: Bool
    }

    private struct SelectionPruneRead: Equatable {
        let rows: [OCVisitorReview.SelectionRow]
        let showsDone: Bool
        let loading: Bool
        let hasMore: Bool
        let failed: Bool
        let available: Bool
        let ready: Bool
    }

    private struct Read: Equatable {
        let visit: Visit
        let retry: Int
        let online: Bool
        let connection: UInt64
        let greeting: UInt64
    }

    private struct ReleaseRead: Equatable {
        let scope: OCVisitorScope?
        let artifact: UInt64
        let connection: UInt64
        let share: UInt64
        let publicRead: UInt64
        let namedRead: UInt64
        let inboxReading: Bool
        let publications: Set<Publication>
    }

    private struct Publication: Hashable, Sendable {
        let namespace: OCVisitorScope.Namespace
        let id: String
    }

    private var visit: Visit { .init(server: workspace.api.scopeID, artifact: item.source) }
    private var currentClient: OCVisitorCommentsAPI? { watching == visit ? source.client : nil }
    private var loading: Bool { source.working || inbox.working || namedInbox.working }
    private var failed: Bool { source.failed || inbox.failed || namedInbox.failed }
    private var available: Bool { workspace.isOnline && (inbox.available || namedInbox.available) }
    private var hasMore: Bool { inbox.nextCursor != nil || namedInbox.nextCursor != nil }
    private var hasCommentsEntry: Bool {
        watching == visit && (failed || (currentClient != nil && (!inbox.listed.isEmpty || !namedInbox.listed.isEmpty || hasMore)))
    }

    private var seenKey: String { "unbound.visitor-comments.seen.\(workspace.profile).\(item.pinID)" }

    private var dictationKey: OCVisitorReview.DictationKey {
        .init(profile: workspace.profile, artifact: item.pinID, sceneID: room?.sceneID)
    }

    private var releaseRead: ReleaseRead {
        .init(scope: workspace.isOnline ? currentClient?.scope : nil,
              artifact: workspace.artifactRevision, connection: workspace.connectionEpoch,
              share: workspace.visitorChanges.shareRevision,
              publicRead: inbox.readRevision, namedRead: namedInbox.readRevision,
              inboxReading: inbox.working || namedInbox.working,
              publications: Set(inbox.listed.lazy.filter { $0.releaseID != nil }.map { .init(namespace: .publicLinks, id: $0.publicationID) })
                  .union(namedInbox.listed.lazy.filter { $0.releaseID != nil }.map { .init(namespace: .namedLinks, id: $0.publicationID) }))
    }

    func body(content: Content) -> some View {
        let rows = displayedRows
        let pins = pagePins(rows)
        let prune = SelectionPruneRead(rows: rows.map { .init(id: $0.id, done: $0.done) },
                                       showsDone: review.showsDone, loading: loading, hasMore: hasMore,
                                       failed: failed, available: available, ready: currentClient != nil)
        content
            .environment(workspace.visitorChanges)
            .environment(\.ocArtifactCommentCovered, showing)
            .overlay {
                if inspectorOpen {
                    Color.clear.contentShape(Rectangle()).onTapGesture {
                        inspectorOpen = false
                        dismissInspector += 1
                    }.accessibilityHidden(true)
                }
            }
            .environment(\.ocVisitorPage, hasCommentsEntry ? OCVisitorPageContext(
                pins: pins, state: pinState, reveal: revealPin, dismiss: { if showing { close() } },
                open: { key in if let row = displayedRows.first(where: { $0.id == key }) { open(row) } }
            ) : nil)
            .modifier(OCVisitorReaderDock {
                if hasCommentsEntry || showing {
                    if showing {
                        panel(rows)
                    } else {
                        bar(rows)
                    }
                }
            } floating: { !folded && showing } typing: { noteFocused } paper: { pinState.paper } opened: { showing })
            .onChange(of: review.seen) { _, seen in
                UserDefaults.standard.set(Array(seen.sorted().suffix(2_048)), forKey: seenKey)
            }
            .onChange(of: prune, initial: true) { _, read in
                review.pruneSelection(read.rows, loading: read.loading, hasMore: read.hasMore,
                                      failed: read.failed, available: read.available, ready: read.ready)
            }
            .onAppear { session.attach(instanceID, key: dictationKey) }
            .task(id: Read(visit: visit, retry: retry, online: workspace.isOnline, connection: workspace.connectionEpoch,
                           greeting: workspace.visitorChanges.connectionRevision)) {
                session.attach(instanceID, key: dictationKey)
                await follow(visit)
            }
            .task(id: releaseRead) { await readReleases(releaseRead) }
            .task(id: FocusRead(id: focus.wrappedValue?.id, ready: currentClient != nil)) { show(focus.wrappedValue) }
            .onChange(of: visit) { _, next in
                if watching != next { handoff.end(); close() }
            }
            .onDisappear {
                session.detach(instanceID, key: dictationKey)
                handoff.end()
                attempt?.end()
                selectingAll?.end()
                watching = nil
            }
    }

    private func bar(_ rows: [OCVisitorReviewRow]) -> some View {
        let openCount = rows.lazy.filter { !$0.done }.count
        let paint = OCVisitorCardPaint(scheme)
        return Button(action: showList) {
            HStack(spacing: 8) {
                Label("Visitor comments", systemImage: "bubble.left.and.bubble.right")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if !rows.isEmpty {
                    Text("\(openCount) open · \(rows.count - openCount) done")
                        .font(.caption).foregroundStyle(paint.muted)
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(paint.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16).ocTarget()
        }
        .buttonStyle(.plain)
        .foregroundStyle(paint.ink).background(paint.surface.ignoresSafeArea(.container, edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(paint.hair).frame(height: 1).allowsHitTesting(false) }
        .accessibilityIdentifier("artifacts.visitor-comments")
    }

    private func panel(_ rows: [OCVisitorReviewRow]) -> some View {
        OCVisitorReviewPanel(review: review, workspace: workspace, directory: workspace.artifactDictationDirectory(item),
                             dictationKey: dictationKey, rows: rows, loading: loading,
                             available: available, canLoadMore: hasMore, failed: failed, problem: problem,
                             sending: attempt != nil, moving: moving ?? (selectingAll == nil ? nil : "selection"), close: close,
                             retry: {
                                 problem = nil
                                 if let client = currentClient {
                                     Task { await refresh(client, publicInbox: inbox, invitedInbox: namedInbox) }
                                 }
                                 else { retry += 1 }
                             },
                             loadMore: {
                                 if let client = currentClient {
                                     Task { await loadMore(client, publicInbox: inbox, invitedInbox: namedInbox) }
                                 }
                             }, toggleAll: toggleAll, open: open, setDone: setDone, send: send,
                             folded: folded, showPin: { _ in revealPin += 1 }, onNoteFocus: { noteFocused = $0 },
                             dismissInspector: dismissInspector, onInspector: { inspectorOpen = $0 })
    }

    private func showList() {
        review.showList()
        showing = true
    }

    private func show(_ wanted: OCVisitorFocus?) {
        guard let wanted, let client = currentClient?.scoped(to: wanted.scope.namespace),
              client.scope == wanted.scope else { return }
        focus.wrappedValue = nil
        showing = true
        guard let comment = wanted.comment else {
            review.showList()
            problem = String(localized: "That comment couldn’t be loaded.")
            return
        }
        let list = wanted.scope.namespace == .publicLinks ? inbox : namedInbox
        let visit = handoff
        list.retain(comment, using: client)
        review.open(key(comment, in: wanted.scope.namespace), done: comment.effectiveState == .done)
        Task {
            guard visit.isCurrent else { return }
            await list.refresh(client)
        }
    }

    private func open(_ row: OCVisitorReviewRow) {
        review.open(row.id, done: row.done)
        showing = true
    }

    private func close() {
        review.leaveNote()
        if let reviewKey {
            if review.retainedDrafts { review.retainDictation(reviewKey) }
            review.releaseDictation(reviewKey)
        }
        attempt?.end()
        selectingAll?.end()
        selectingAll = nil
        showing = false
        noteFocused = false
        inspectorOpen = false
        review.showList()
    }

    private func follow(_ next: Visit) async {
        let visitTag = "\(next.server.uuidString)|\(workspace.profile)|\(item.pinID)"
        if watching != next {
            handoff.end()
            let sameSession = session.loadedVisit == visitTag
            if !sameSession {
                if session.loadedVisit != nil { close() }
                let seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
                review = OCUnsent.value(dictationKey, as: OCVisitorReview.self) ?? OCVisitorReview(seen: seen)
                // A saved note can be offered again, but the old reader's detail is closed.
                review.showList()
                session.loadedVisit = visitTag
                problem = nil
                moving = nil
            }
            handoff = OCVisitorVisit()
            if !sameSession {
                session.inbox = OCVisitorInbox()
                session.namedInbox = OCVisitorInbox()
            }
            source = OCVisitorSource()
            watching = next
            reviewKey = dictationKey
            pinState.clear()
            publicSupportsState = false
        }
        let result = source, publicInbox = inbox, invitedInbox = namedInbox
        if result.client == nil {
            if let knownScope, case .published(let id) = item.source, id == knownScope.artifactID,
               !knownScope.directory.isEmpty {
                result.seed(OCVisitorCommentsAPI(api: workspace.api,
                    scope: OCVisitorScope(artifactID: knownScope.artifactID, directory: knownScope.directory)))
            } else {
                await result.load {
                    try await OCVisitorCommentsAPI.forArtifact(item, library: OCArtifactLibrary(api: workspace.api))
                }
            }
        }
        guard let client = result.client, !Task.isCancelled else { return }
        async let publicUpdates: Void = follow(client, inbox: publicInbox)
        async let invitedUpdates: Void = follow(client.scoped(to: .namedLinks), inbox: invitedInbox)
        _ = await (publicUpdates, invitedUpdates)
    }

    private func follow(_ client: OCVisitorCommentsAPI, inbox: OCVisitorInbox) async {
        let updates = workspace.visitorChanges.updates(for: client.scope)
        if !workspace.sceneInBackground {
            await inbox.refresh(client)
        }
        for await _ in updates {
            guard !Task.isCancelled else { return }
            if !workspace.sceneInBackground { await inbox.refresh(client) }
        }
    }

    private func refresh(_ client: OCVisitorCommentsAPI, publicInbox: OCVisitorInbox, invitedInbox: OCVisitorInbox) async {
        async let open: Void = publicInbox.refresh(client)
        async let invited: Void = invitedInbox.refresh(client.scoped(to: .namedLinks))
        _ = await (open, invited)
    }

    private func loadMore(_ client: OCVisitorCommentsAPI, publicInbox: OCVisitorInbox, invitedInbox: OCVisitorInbox) async {
        async let open: Void = publicInbox.loadMore(client)
        async let invited: Void = invitedInbox.loadMore(client.scoped(to: .namedLinks))
        _ = await (open, invited)
    }

    private func toggleAll() {
        guard selectingAll == nil, !failed, !loading else { return }
        if !hasMore {
            review.toggleAll(displayedRows.filter { $0.done == review.showsDone }.map(\.id))
            return
        }
        guard let client = currentClient else { return }
        let selection = OCVisitorVisit()
        let publicInbox = inbox, invitedInbox = namedInbox
        let tab = review.showsDone
        (selectingAll, problem) = (selection, nil)
        Task {
            defer { if selectingAll === selection { selectingAll = nil } }
            do {
                var publicCursors = Set<String>(), namedCursors = Set<String>()
                while publicInbox.nextCursor != nil || invitedInbox.nextCursor != nil {
                    try selection.check()
                    if let cursor = publicInbox.nextCursor, !publicCursors.insert(cursor).inserted {
                        throw OCError("OpenCode didn’t confirm the entire selection.")
                    }
                    if let cursor = invitedInbox.nextCursor, !namedCursors.insert(cursor).inserted {
                        throw OCError("OpenCode didn’t confirm the entire selection.")
                    }
                    await loadMore(client, publicInbox: publicInbox, invitedInbox: invitedInbox)
                    if publicInbox.failed || invitedInbox.failed { throw OCError("Couldn’t load all visitor comments.") }
                }
                try selection.check()
                guard review.showsDone == tab else { return }
                review.toggleAll(displayedRows.filter { $0.done == tab }.map(\.id))
            } catch is CancellationError {}
            catch {
                if selection.isCurrent { problem = OCServerSelection.explain(error) }
            }
        }
    }

    private func readReleases(_ read: ReleaseRead) async {
        guard !read.inboxReading, let scope = read.scope, let client = currentClient, client.scope == scope else { return }
        guard !read.publications.isEmpty else { return }
        async let supportsState = (try? await client.managesCommentState()) == true
        var current: [Publication: OCVisitorCommentsAPI.ActiveRelease] = [:]
        await withTaskGroup(of: (Publication, OCVisitorCommentsAPI.ActiveRelease?).self) { group in
            for link in read.publications {
                group.addTask {
                    (link, await client.scoped(to: link.namespace).activeShare(publicationID: link.id))
                }
            }
            for await (link, value) in group {
                if let value { current[link] = value }
            }
        }
        guard !Task.isCancelled else { return }
        publicSupportsState = await supportsState
        activeReleases = (read, current)
    }

    private var releases: [Publication: OCVisitorCommentsAPI.ActiveRelease] {
        activeReleases.flatMap { $0.read == releaseRead ? $0.values : nil } ?? [:]
    }

    private struct CommentKey: Hashable {
        let id: String
        let publicationID: String
        let release: String?

        init(_ comment: OCVisitorComment) {
            id = comment.id
            publicationID = comment.publicationID
            release = comment.release
        }
    }

    private var displayedRows: [OCVisitorReviewRow] {
        guard let client = currentClient else { return [] }
        let current = releases
        let resolvedPublications = activeReleases?.read == releaseRead
        let publicClient = client.scoped(to: .publicLinks)
        let namedClient = client.scoped(to: .namedLinks)
        let publicLoaded = Set(inbox.comments.map(CommentKey.init))
        let namedLoaded = Set(namedInbox.comments.map(CommentKey.init))
        let combined = inbox.listed.map { (key($0, in: .publicLinks), OCVisitorScope.Namespace.publicLinks, $0, $0.date) }
            + namedInbox.listed.map { (key($0, in: .namedLinks), OCVisitorScope.Namespace.namedLinks, $0, $0.date) }
        let ordered = combined.sorted {
            if let left = $0.3, let right = $1.3, left != right { return left > right }
            if ($0.3 != nil) != ($1.3 != nil) { return $0.3 != nil }
            return $0.0 < $1.0
        }
        return ordered.enumerated().map { index, record in
            let (key, namespace, comment, _) = record
            let list = namespace == .namedLinks ? namedInbox : inbox
            let scoped = namespace == .namedLinks ? namedClient : publicClient
            let loaded = namespace == .namedLinks ? namedLoaded : publicLoaded
            let unavailable = list.isUnavailable(scoped.scope.identity(for: comment))
            let status = pinState.locations[key]
            let release = current[.init(namespace: namespace, id: comment.publicationID)]
            let earlier = comment.isFromEarlierRelease(than: release?.release)
            let cannotLocate = comment.releaseID == nil || comment.entry == nil
                || (resolvedPublications && release?.source == nil)
                || (comment.anchor?.path == nil && comment.nearbyLabel == nil)
            let canLocate = !unavailable && !earlier && comment.effectiveState != .done && comment.anchor != nil
            return .init(id: key, number: index + 1, namespace: namespace, comment: comment,
                         verifiedEmail: namespace == .namedLinks ? comment.verifiedEmail : nil,
                         done: comment.effectiveState == .done,
                         earlier: earlier,
                         // An alert's comment from a later page can't change status until that page loads.
                         canSetState: !unavailable && comment.releaseID != nil && (namespace == .namedLinks || publicSupportsState)
                             && loaded.contains(CommentKey(comment)), unavailable: unavailable,
                         pinMissing: canLocate && (cannotLocate || status == false),
                         pinLocated: canLocate && !cannotLocate && release != nil && status == true)
        }
    }

    private func key(_ comment: OCVisitorComment, in namespace: OCVisitorScope.Namespace) -> String {
        [namespace.rawValue, comment.publicationID, comment.release ?? "", comment.id]
            .map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    }

    private func pagePins(_ rows: [OCVisitorReviewRow]) -> [OCVisitorPageContext.Pin] {
        guard !rows.isEmpty else { return [] }
        let current = releases
        return rows.compactMap { row in
            let comment = row.comment
            guard !row.done, !row.unavailable, let release = comment.releaseID,
                  let active = current[.init(namespace: row.namespace, id: comment.publicationID)], release == active.release,
                  let source = active.source, let path = comment.entry, let anchor = comment.anchor else { return nil }
            return .init(mark: .init(key: row.id, path: path, number: row.number, name: row.pinName,
                                     label: String(localized: "Guest comment \(row.number) from \(row.author)"),
                                     nearby: comment.nearbyLabel ?? "", chosen: showing && row.id == review.detail,
                                     anchor: anchor), source: source)
        }
    }

    private func setDone(_ row: OCVisitorReviewRow) {
        guard moving == nil, let client = currentClient?.scoped(to: row.namespace) else { return }
        let list = row.namespace == .publicLinks ? inbox : namedInbox
        let session = handoff
        let next: OCVisitorComment.State = row.done ? .open : .done
        (moving, problem) = (row.id, nil)
        Task {
            defer { if session.isCurrent { moving = nil } }
            do {
                try await list.setState(next, for: row.comment, using: client)
                try session.check()
                if review.detail == row.id {
                    review.filter(done: next == .done)
                    review.showList()
                }
            } catch is CancellationError {}
            catch {
                if session.isCurrent { problem = OCServerSelection.explain(error) }
            }
        }
    }

    private func send(_ rows: [OCVisitorReviewRow], _ group: Bool) {
        guard attempt == nil, moving == nil, selectingAll == nil else { return }
        guard !rows.isEmpty else {
            problem = String(localized: "No selected visitor comments are ready to send.")
            return
        }
        guard let client = currentClient else {
            problem = String(localized: "Visitor comments are still loading. Try again in a moment.")
            return
        }
        guard !rows.contains(where: \.unavailable) else {
            problem = String(localized: "Refresh the selected comments before sending.")
            return
        }
        let ids = rows.map(\.id)
        if group {
            let ready = Set(displayedRows.lazy.filter { row in
                row.done == review.showsDone && !row.unavailable && review.selected.contains(row.id)
            }.map(\.id))
            // Do not silently turn a stale tap into a smaller batch after a refresh.
            guard Set(ids).isSubset(of: ready) else {
                problem = String(localized: "The selection changed. Review the selected comments and try again.")
                return
            }
            guard !ids.contains(where: review.blocksGroupSend) else {
                problem = String(localized: "Finish the note for each selected comment before sending.")
                return
            }
        } else {
            guard rows.count == 1, rows.first?.id == review.detail else {
                problem = String(localized: "Open the comment again before sending.")
                return
            }
        }
        let sheetVisit = OCVisitorVisit()
        let artifactVisit = handoff
        let namespaces = Dictionary(uniqueKeysWithValues: rows.map { ($0.number, $0.namespace) })
        let batch = OCVisitorFeedbackBatch(artifactID: client.scope.artifactID, artifactTitle: item.title,
            quotes: rows.map { $0.quote(note: review.notes[$0.id] ?? "") },
            note: group ? review.selectionNote : "")
        (attempt, problem) = (sheetVisit, nil)
        Task {
            defer { if attempt === sheetVisit { attempt = nil } }
            do {
                let chat = try await workspace.prepareVisitorFeedback(batch, for: item, using: client,
                    artifactVisit: artifactVisit, sheetVisit: sheetVisit) { quote in
                    guard let number = quote.number, let namespace = namespaces[number] else { return nil }
                    return client.scoped(to: namespace)
                }
                try artifactVisit.check()
                try sheetVisit.check()
                review.sent(ids, isSelection: group)
                if group { review.retainSelection([]) }
                review.releaseDictation(dictationKey)
                close()
                workspace.select(chat)
                showChat()
            } catch is CancellationError {}
            catch let issue as OCVisitorCommentsAPI.QuoteIssue {
                guard artifactVisit.isCurrent, sheetVisit.isCurrent else { return }
                let namespace = issue.identity.scope.namespace
                (namespace == .publicLinks ? inbox : namedInbox).applyQuoteIssue(issue)
                if case .current(let current) = issue.read {
                    review.inspect(key(current, in: namespace))
                }
                problem = issue.localizedDescription
            }
            catch {
                if sheetVisit.isCurrent { problem = OCServerSelection.explain(error) }
            }
        }
    }
}

extension OCVisitorReviewRow {
    func quote(note: String) -> OCVisitorFeedbackBatch.Quote {
        .init(comment: comment, note: note, number: number,
              earlierVersion: earlier, emailVerified: verifiedEmail != nil,
              pinMissing: pinMissing)
    }
}

/// The card is part of the reader's layout; WebKit gets only the space above it.
struct OCVisitorReaderDock<Dock: View>: ViewModifier {
    @ViewBuilder let dock: () -> Dock
    let floating: () -> Bool
    let typing: () -> Bool
    let paper: () -> UInt32?
    var opened: () -> Bool = { false }
    @Environment(\.duetPalette) private var palette

    static func heightLimit(_ available: CGFloat, typing: Bool) -> CGFloat {
        let fraction = typing ? 0.73 : 0.64
        // On a low device with the keyboard open, don't squeeze out the composer.
        return min(available, max(typing ? 157 : 0, available * fraction))
    }

    func body(content: Content) -> some View {
        GeometryReader { reader in
            let floats = floating(), isOpen = opened(), composing = typing()
            let limit = floats || isOpen ? Self.heightLimit(reader.size.height, typing: composing) : reader.size.height
            OCVisitorReaderStack(dockLimit: limit) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 0) {
                    let size = floats
                        ? CGSize(width: max(0, min(560, reader.size.width - 20)), height: reader.size.height)
                        : reader.size
                    // Changing posture changes the layout, not the editor mounted in it.
                    dock()
                        .environment(\.ocVisitorComposeRoom, isOpen ? size : nil)
                        .fixedSize(horizontal: false, vertical: !isOpen)
                        .frame(maxWidth: floats ? 560 : .infinity)
                        .padding(.horizontal, floats ? 10 : 0)
                        .padding(.top, floats ? 3 : 0)
                        .padding(.bottom, floats ? (composing ? 6 : Self.bottomPadding) : 0)
                        .frame(maxWidth: .infinity)
                        .background {
                            if floats {
                                (paper().map { Color(duetHex: $0) } ?? palette.background)
                                    .ignoresSafeArea(.container, edges: .bottom)
                            }
                        }
                }
            }
        }
    }

    private static var bottomPadding: CGFloat {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? 22 : 12
        #else
        12
        #endif
    }
}


/// Give unused space in the height cap back to the reader, not to a spacer around the card.
private struct OCVisitorReaderStack: Layout {
    let dockLimit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let limit = min(bounds.height, dockLimit)
        let measured = subviews[1].sizeThatFits(.init(width: bounds.width, height: limit))
        let dockHeight = min(limit, measured.height)
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: bounds.width, height: bounds.height - dockHeight))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading,
                          proposal: .init(width: bounds.width, height: dockHeight))
    }
}

extension EnvironmentValues {
    /// Use the free space in the reader, not the short intrinsic height of a comment card.
    @Entry var ocVisitorComposeRoom: CGSize?
}
