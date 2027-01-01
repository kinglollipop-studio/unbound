import SwiftUI

/// Review guests' feedback beside the artifact, without touching the owner's own annotations.
struct OCVisitorFeedback: ViewModifier {
    let workspace: OCWorkspace
    let item: OCArtifactItem
    let showChat: () -> Void
    var focus: Binding<OCVisitorFocus?> = .constant(nil)
    /// The verified comment scope a tapped alert already proved for this artifact.
    var knownScope: OCVisitorScope? = nil
    @State private var inbox = OCVisitorInbox()
    @State private var namedInbox = OCVisitorInbox()
    @State private var source = OCVisitorSource()
    @State private var review = OCVisitorReview()
    @State private var handoff = OCVisitorVisit()
    @State private var attempt: OCVisitorVisit?
    @State private var selectingAll: OCVisitorVisit?
    @State private var watching: Visit?
    @State private var retry = 0
    @State private var showing = false
    @State private var hasOpenedPanel = false
    @State private var panelWidth: CGFloat = 0
    @State private var problem: String?
    @State private var moving: String?
    @State private var publicSupportsState = false
    @State private var activeReleases: (read: ReleaseRead, values: [Publication: OCVisitorCommentsAPI.ActiveRelease])?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct Visit: Equatable {
        let server: UUID
        let artifact: OCArtifactItem.Source
    }

    private struct FocusRead: Equatable {
        let id: String?
        let ready: Bool
    }

    private struct Read: Equatable {
        let visit: Visit
        let retry: Int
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
    private var hasSideRoom: Bool { panelWidth > 0 }
    private var loading: Bool { source.working || inbox.working || namedInbox.working }
    private var failed: Bool { source.failed || inbox.failed || namedInbox.failed }
    private var available: Bool { workspace.isOnline && (inbox.available || namedInbox.available) }
    private var hasMore: Bool { inbox.nextCursor != nil || namedInbox.nextCursor != nil }
    private var hasCommentsEntry: Bool {
        watching == visit && (failed || (currentClient != nil && (!inbox.listed.isEmpty || !namedInbox.listed.isEmpty || hasMore)))
    }

    private var seenKey: String { "unbound.visitor-comments.seen.\(workspace.profile).\(item.pinID)" }

    private var dictationKey: OCVisitorReview.DictationKey { .init(profile: workspace.profile, artifact: item.pinID) }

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
        content
            .environment(workspace.visitorChanges)
            .environment(\.ocArtifactCommentCovered, showing && !hasSideRoom)
            .environment(\.ocVisitorPage, !hasCommentsEntry ? nil : OCVisitorPageContext(pins: pins) { key in
                if let row = displayedRows.first(where: { $0.id == key }) { open(row) }
            })
            .modifier(OCVisitorReaderInsets {
                if hasCommentsEntry { bar(rows) }
            } panel: {
                if hasSideRoom && showing {
                    panel(rows)
                        .frame(width: panelWidth)
                        .overlay(alignment: .leading) { Divider() }
                }
            })
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width.rounded()
            } action: { width in
                let fits = width >= (typeSize.isAccessibilitySize ? 900 : 700)
                #if os(iOS)
                let beside = fits && UIDevice.current.userInterfaceIdiom == .pad
                #else
                let beside = fits
                #endif
                panelWidth = beside ? min(427, max(334, width * 0.39)) : 0
            }
            .sheet(isPresented: Binding {
                showing && !hasSideRoom
            } set: { presented in
                if !presented && !hasSideRoom { close() }
            }) {
                #if os(iOS)
                panel(displayedRows)
                    .presentationDetents(review.detail == nil ? [.large] : [.medium, .large])
                    .presentationDragIndicator(.visible)
                    .interactiveDismissDisabled(attempt != nil)
                #else
                panel(displayedRows).frame(minWidth: 360, idealWidth: 440, minHeight: 380, idealHeight: 520)
                #endif
            }
            .onChange(of: hasSideRoom && !rows.isEmpty, initial: true) { _, wide in
                if wide && !hasOpenedPanel { showList() }
            }
            .onChange(of: review.seen) { _, seen in
                UserDefaults.standard.set(Array(seen.sorted().suffix(2_048)), forKey: seenKey)
            }
            .onChange(of: rows.map(\.id)) { _, _ in pruneSelection() }
            .onChange(of: rows.filter(\.done).map(\.id)) { _, _ in pruneSelection() }
            .task(id: Read(visit: visit, retry: retry)) { await follow(visit) }
            .task(id: releaseRead) { await readReleases(releaseRead) }
            .task(id: FocusRead(id: focus.wrappedValue?.id, ready: currentClient != nil)) { show(focus.wrappedValue) }
            .onChange(of: visit) { _, next in
                if watching != next { handoff.end(); close() }
            }
            .onDisappear {
                handoff.end()
                attempt?.end()
                watching = nil
            }
    }

    private func bar(_ rows: [OCVisitorReviewRow]) -> some View {
        let openCount = rows.lazy.filter { !$0.done }.count
        let newCount = rows.lazy.filter { !$0.done && !review.seen.contains($0.id) }.count
        return Button {
            if showing { close() } else { showList() }
        } label: {
            HStack(spacing: 10) {
                Label("Visitor comments", systemImage: "bubble.left.and.bubble.right").font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                if newCount > 0 { Text("\(newCount) new").font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk) }
                else if !rows.isEmpty {
                    Text("\(openCount) open · \(rows.count - openCount) done")
                        .font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk)
                }
                Image(systemName: showing ? "xmark" : "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(palette.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 6).ocTarget()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink).background(palette.surface)
        .overlay(alignment: .top) { Divider() }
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
                             }, toggleAll: toggleAll, open: open, setDone: setDone, send: send)
    }

    private func showList() {
        hasOpenedPanel = true
        review.showList()
        showing = true
    }

    private func show(_ wanted: OCVisitorFocus?) {
        guard let wanted, let client = currentClient?.scoped(to: wanted.scope.namespace),
              client.scope == wanted.scope else { return }
        focus.wrappedValue = nil
        hasOpenedPanel = true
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
        hasOpenedPanel = true
        review.open(row.id, done: row.done)
        showing = true
    }

    private func close() {
        review.leaveNote()
        review.releaseDictation(dictationKey)
        attempt?.end()
        selectingAll?.end()
        selectingAll = nil
        showing = false
        review.showList()
    }

    private func pruneSelection() {
        guard !failed else { return }
        let eligible = displayedRows.lazy.filter { $0.done == review.showsDone }.map(\.id)
        review.retainSelection(Set(eligible))
    }

    private func follow(_ next: Visit) async {
        if watching != next {
            handoff.end()
            close()
            let seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
            (handoff, inbox, namedInbox, source, watching) = (OCVisitorVisit(), OCVisitorInbox(), OCVisitorInbox(), OCVisitorSource(), next)
            (review, problem, moving, hasOpenedPanel) = (OCUnsent.value(dictationKey, as: OCVisitorReview.self) ?? OCVisitorReview(seen: seen), nil, nil, false)
            publicSupportsState = false
        }
        let result = source, publicInbox = inbox, invitedInbox = namedInbox
        if let knownScope, case .published(let id) = item.source, id == knownScope.artifactID,
           !knownScope.directory.isEmpty {
            result.seed(OCVisitorCommentsAPI(api: workspace.api,
                scope: OCVisitorScope(artifactID: knownScope.artifactID, directory: knownScope.directory)))
        } else {
            await result.load {
                try await OCVisitorCommentsAPI.forArtifact(item, library: OCArtifactLibrary(api: workspace.api))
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

    private var displayedRows: [OCVisitorReviewRow] {
        guard let client = currentClient else { return [] }
        let current = releases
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
            let unavailable = list.isUnavailable(client.scoped(to: namespace).scope.identity(for: comment))
            return .init(id: key, number: index + 1, namespace: namespace, comment: comment,
                         verifiedEmail: namespace == .namedLinks ? comment.verifiedEmail : nil,
                         done: comment.effectiveState == .done,
                         earlier: comment.isFromEarlierRelease(than: current[.init(namespace: namespace, id: comment.publicationID)]?.release),
                         // An alert's comment from a later page can't change status until that page loads.
                         canSetState: !unavailable && comment.releaseID != nil && (namespace == .namedLinks || publicSupportsState)
                             && list.comments.contains {
                                 $0.id == comment.id && $0.publicationID == comment.publicationID && $0.release == comment.release
                             }, unavailable: unavailable)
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
                  let source = active.source, let path = comment.entry, let label = comment.nearbyLabel else { return nil }
            return .init(mark: .init(key: row.id, path: path, number: row.number, name: row.pinName,
                                     label: String(localized: "Guest comment \(row.number) from \(row.author)"),
                                     nearby: label, chosen: showing && row.id == review.detail), source: source)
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
        guard attempt == nil, moving == nil, selectingAll == nil, !rows.isEmpty, !rows.contains(where: \.unavailable),
              let client = currentClient else { return }
        let ids = Set(rows.map(\.id))
        if group {
            guard ids == review.selected, !ids.contains(where: review.blocksGroupSend) else { return }
        } else {
            guard rows.count == 1, rows.first?.id == review.detail else { return }
        }
        let sheetVisit = OCVisitorVisit()
        let artifactVisit = handoff
        let namespaces = Dictionary(uniqueKeysWithValues: rows.map { ($0.number, $0.namespace) })
        let batch = OCVisitorFeedbackBatch(artifactID: client.scope.artifactID, artifactTitle: item.title,
            quotes: rows.map {
                .init(comment: $0.comment, note: review.notes[$0.id] ?? "", number: $0.number,
                      earlierVersion: $0.earlier, emailVerified: $0.verifiedEmail != nil)
            }, note: group ? review.selectionNote : "")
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
                review.sent(rows.map(\.id), isSelection: group)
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

struct OCVisitorReaderInsets<Bar: View, Panel: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar
    @ViewBuilder let panel: () -> Panel

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0, content: bar)
            .safeAreaInset(edge: .trailing, spacing: 0, content: panel)
    }
}
