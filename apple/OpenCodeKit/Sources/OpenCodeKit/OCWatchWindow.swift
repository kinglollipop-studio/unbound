import ImageIO
import SwiftUI

extension EnvironmentValues {
    @Entry var ocWatchKeyboardVisible = false
    /// Lets hosted tests exercise assistive controls without changing system settings.
    @Entry var ocWatchAssistiveControls: Bool? = nil
}

extension View {
    /// Float a current picture above the chat without changing its layout.
    func ocWatchWindow(app: OpenCodeApplication, workspace: OCWorkspace, edgeInsets: EdgeInsets = .init(),
                       chatDockEdges: HorizontalEdge.Set = [], dockChatID: String? = nil) -> some View {
        OCWatchWindow(app: app, workspace: workspace, edgeInsets: edgeInsets, chatDockEdges: chatDockEdges,
                      dockChatID: dockChatID, content: self)
    }

    /// The Mac shows the server's Chrome inside the Computer page, beside the sidebar.
    @ViewBuilder func ocServerChromePage(app: OpenCodeApplication, workspace: OCWorkspace) -> some View {
        #if os(macOS)
        overlay {
            if let turn = workspace.watch.turn {
                OCServerChromeScreen(turn: turn, serverName: app.server.name.isEmpty ? "Your server" : app.server.name) {
                    workspace.watch.endTurn()
                }
                .id(turn.id)
            }
        }
        #else
        self
        #endif
    }
}

private struct OCWatchPreviewID: Hashable {
    let scope: UUID
    let entry: String
    let surface: String?
}

private struct OCWatchWindow<Content: View>: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let edgeInsets: EdgeInsets
    let chatDockEdges: HorizontalEdge.Set
    let dockChatID: String?
    let content: Content
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.ocWatchKeyboardVisible) private var keyboardVisible
    @State private var keyboardSpace = KeyboardSpace()
    @State private var keyboardRoom: CGSize?
    @State private var viewportSize: CGSize = .zero
    @State private var previous = OCWatchRoster()
    @State private var selection = OCWatchSelection()
    @State private var pictures: [OCWatchPreviewID: DecodedStill] = [:]
    @State private var failedStills: Set<OCWatchStillID> = []
    @State private var failures: [OCWatchPreviewID: String] = [:]
    @State private var live: OCWatchPreviewID?
    @State private var reconnecting: OCWatchPreviewID?
    @State private var resumeLive: OCWatchPreviewID?
    @State private var restored: PresentedPicture?
    @State private var queuedRestore = false
    @State private var lastPicture: HeldPicture?
    @State private var retry = 0
    @State private var mountGeneration = UUID()
    @State private var picked: OCWatchPreviewID?
    @State private var cycleHandoff: CycleHandoff?
    @State private var displayedFrame: CycleFrame?
    @State private var cycleArrival: CycleFrame?
    @State private var cycleControlsUntil: Date?
    @State private var cyclePanelAspect: CGFloat?
    @State private var picking: OCWatchPickerPresentation?
    @State private var afterPicker: OCWatchRoster.Entry?
    @State private var openShared: OCWatchRoster.Entry?
    @AppStorage("unbound.watch.putAway") private var putAway = false
    @AppStorage("unbound.watch.dock.portrait.right") private var portraitRight = true
    @AppStorage("unbound.watch.dock.portrait.height") private var portraitHeight = 0.65
    @AppStorage("unbound.watch.dock.landscape.right") private var landscapeRight = true
    @AppStorage("unbound.watch.dock.landscape.height") private var landscapeHeight = 0.65
    #if os(macOS)
    @State private var returns = false
    #endif

    private var watch: OCWatch { workspace.watch }
    private var serverName: String { app.server.name.isEmpty ? "Your server" : app.server.name }
    private var directory: String? { workspace.thread?.session.directory ?? workspace.selected?.directory ?? workspace.home }
    private var chat: String { workspace.activeID ?? "" }

    private var input: OCWatchRoster {
        OCWatchRoster(uses: watch.log.uses, asks: workspace.takeoverAsks, decisions: workspace.taskDecisionOwners,
                      previous: previous, hidden: watch.log.hidden)
    }

    private var entries: [OCWatchRoster.Entry] {
        let input = input
        return input.ids.compactMap { input[$0] }.filter {
            if $0.screen == nil { return $0.use?.isOver != true }
            return !$0.requests(workspace.takeoverAsks).isEmpty
                || ($0.use?.isOver != true && ($0.broadcasting || !$0.attention.isEmpty))
        }
    }

    /// The roster can include notices and ended screens. Neither is itself a picture.
    private var availableEntries: [OCWatchRoster.Entry] {
        let input = input
        return input.ids.compactMap { input[$0] } + watch.log.retiredStills.map {
            OCWatchRoster.Entry(id: OCWatchRoster.chatID($0.id), screen: nil, sessions: [$0.id], use: $0)
        }
    }

    private var needsYou: Bool {
        entries.contains { !$0.attention.isEmpty }
            || (workspace.isOnline && !workspace.takeoverAsks.isEmpty)
            || workspace.secretRequests.contains { !$0.stopped }
    }

    /// Pending requests whose cards are not in the conversation currently shown.
    private var pendingRequestSession: String? {
        let showing = chat
        if workspace.isOnline, let ask = workspace.takeoverAsks.first(where: { !$0.belongs(to: showing) }) {
            return ask.rootID
        }
        if let secret = workspace.secretRequests.first(where: { !$0.stopped && !$0.belongs(to: showing) }) {
            return secret.rootID
        }
        return nil
    }

    private var tabTarget: OCWatchRoster.Entry? {
        let available = availableEntries
        if workspace.isOnline,
           let screen = available.first(where: { $0.broadcasting && ready($0) }) { return screen }
        let still = available.compactMap { entry in
            pictures[previewID(entry)].map { (entry: entry, received: $0.id.received) }
        }.max { $0.received < $1.received }
        if let held = heldPicture, held.received > (still?.received ?? .distantPast) {
            return available.first { previewID($0) == held.id } ?? held.entry
        }
        if let still { return still.entry }
        // A proved broadcast can reconnect before its first snapshot is ready.
        return workspace.isOnline ? available.first { $0.broadcasting && previewID($0) == resumeLive } : nil
    }

    private func ended(_ entry: OCWatchRoster.Entry) -> Bool { entry.use?.isOver == true }

    private var heldPicture: HeldPicture? {
        guard let lastPicture, lastPicture.id.scope == workspace.api.scopeID,
              lastPicture.until.map({ $0 > .now }) ?? true,
              !wasDeleted(lastPicture) else { return nil }
        return lastPicture
    }

    private func wasDeleted(_ picture: HeldPicture) -> Bool {
        guard let session = picture.entry.use?.id, let deletion = watch.log.recentDeletions[session] else { return false }
        return deletion >= picture.received
    }

    private var roster: OCWatchSelection {
        var value = selection
        value.update(entries.map(\.id), requests: input.requests)
        return value
    }

    private var showsOverlay: Bool {
        scenePhase != .background && app.tab != .sessions && watch.turn == nil && watch.opened == nil && picking == nil
    }

    private var restoredEntry: OCWatchRoster.Entry? {
        guard let restored, restored.chat == chat else { return nil }
        return availableEntries.first { restored.matches(previewID($0)) }
            ?? heldPicture.flatMap { restored.matches($0.id) ? $0.entry : nil }
    }

    private func sourceHasEnded(_ entry: OCWatchRoster.Entry) -> Bool {
        ended(entry) || (entry.screen != nil && !entry.broadcasting)
    }

    private var readyAfterEnd: OCWatchRoster.Entry? {
        guard workspace.isOnline, !putAway, cycleHandoff == nil, restored?.advancesWhenEnded == true,
              let current = restoredEntry, sourceHasEnded(current) else { return nil }
        let currentID = previewID(current)
        let ready = entries.filter { previewID($0) != currentID && canCycleTo($0) && self.ready($0) }
        let selected = roster.selected
        return ready.first { $0.id == selected } ?? ready.first
    }

    private var candidate: OCWatchRoster.Entry? {
        guard showsOverlay else { return nil }
        if !putAway, let handoff = cycleHandoff, handoff.chat == chat, handoff.originID.scope == workspace.api.scopeID,
           !cycleOriginWasDeleted(handoff) {
            if let origin = availableEntries.first(where: { previewID($0) == handoff.originID }) { return origin }
            if handoff.image != nil {
                var last = handoff.origin
                last.broadcasting = false
                last.mayOpen = false
                return last
            }
        }
        if !putAway, let entry = restoredEntry { return readyAfterEnd ?? entry }
        guard workspace.isOnline else { return putAway ? tabTarget : nil }
        let roster = roster
        let possible = entries.filter { issue($0) == nil }
        if putAway {
            // Discover live pixels even if a still is already keeping the tab visible.
            return possible.first { $0.broadcasting && ready($0) }
                ?? possible.first(where: \.broadcasting) ?? tabTarget
        }
        if let selected = possible.first(where: { $0.id == roster.selected }) {
            let id = previewID(selected)
            if ready(selected) || picked == id || resumeLive == id || reconnecting == id { return selected }
            return possible.first(where: ready) ?? selected
        }
        return possible.first(where: ready) ?? possible.first
    }

    private func name(_ id: String) -> String {
        if let owner = watch.owners[id] { return owner.rootID == id ? owner.name : owner.sessionName }
        return workspace.takeoverAsks.first { $0.sessionID == id }.flatMap { watch.owners[$0.rootID]?.name } ?? "Conversation"
    }

    private func name(_ entry: OCWatchRoster.Entry) -> String {
        if let screen = entry.screen { return screen.name }
        if entry.use?.picture != nil { return watch.attribution(for: entry).lead?.fullName ?? "Screenshot" }
        return entry.sessions.first.map(name) ?? "Conversation"
    }

    private func stillID(_ entry: OCWatchRoster.Entry) -> OCWatchStillID? {
        guard entry.screen == nil, entry.use?.pictureIsOld == false else { return nil }
        return entry.use?.stillID(in: workspace.api.scopeID)
    }

    private func previewID(_ entry: OCWatchRoster.Entry) -> OCWatchPreviewID {
        // The member displayed in a shared row may change; its physical screen has not.
        .init(scope: workspace.api.scopeID, entry: entry.id,
              surface: entry.screen == nil ? entry.use?.surfaceBeganWith : nil)
    }

    private func ready(_ entry: OCWatchRoster.Entry) -> Bool {
        if entry.screen != nil { return workspace.isOnline && live == previewID(entry) }
        return stillID(entry) != nil && pictures[previewID(entry)] != nil && issue(entry) == nil
    }

    private func canPreview(_ entry: OCWatchRoster.Entry) -> Bool {
        entry.broadcasting || stillID(entry) != nil
    }

    private func issue(_ entry: OCWatchRoster.Entry) -> String? {
        if let still = stillID(entry), failedStills.contains(still), pictures[previewID(entry)] == nil {
            return "Couldn’t open this screenshot."
        }
        return failures[previewID(entry)] ?? (canPreview(entry) ? nil : "No current picture of this screen.")
    }

    private func preferredWidth(in room: OCWatchOverlayRoom, landscape: Bool) -> CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad { return 388 }
        return landscape && room.messageArea.width >= 520 ? 350 : 286
        #else
        return 400
        #endif
    }

    private func minimumWidth(in room: OCWatchOverlayRoom) -> CGFloat {
        guard room.messageArea.width >= 500 else { return 236 }
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? 320 : 236
        #else
        return 340
        #endif
    }

    var body: some View {
        content.overlayPreferenceValue(OCWatchChatBounds.self) { allBounds in
            GeometryReader { geometry in
                let viewport = CGRect(origin: .zero, size: geometry.size)
                let active = allBounds[chat]
                let origin = (dockChatID ?? workspace.shownOrigin?.id).flatMap { allBounds[$0] }
                Group {
                    if showsOverlay, let bounds = previewBounds(active: active, origin: origin) {
                        let room = OCWatchOverlayRoom(in: viewport, parts: bounds, geometry: geometry,
                                                      edgeInsets: edgeInsets, chatDockEdges: chatDockEdges)
                        previews(in: room, landscape: viewport.width > viewport.height)
                    }
                }
                .onChange(of: geometry.size, initial: true) { _, size in
                    trackKeyboardRoom(size)
                }
            }
        }
        .onChange(of: keyboardVisible) { _, visible in
            if !visible {
                keyboardSpace = KeyboardSpace()
                if viewportSize != .zero { keyboardRoom = viewportSize }
            }
        }
        .background { loadStills }
        .background { cycleLoader }
        .onChange(of: input, initial: true) { _, input in
            previous = input
            selection.update(entries.map(\.id), requests: input.requests)
            if let handoff = cycleHandoff {
                if cycleOriginWasDeleted(handoff) {
                    cycleHandoff = nil
                } else if cycleTarget == nil {
                    cycle(handoff.direction)
                }
            }
        }
        .onChange(of: availableEntries, initial: true) { _, available in
            let active = Set(available.map(previewID))
            failures = failures.filter { active.contains($0.key) }
            if let picked, !active.contains(picked) { clearChoice() }
            if let resumeLive, !active.contains(resumeLive) { self.resumeLive = nil }
            if let cycleArrival, !hasCurrentBroadcast(cycleArrival, in: available) { self.cycleArrival = nil }
            if let displayedFrame, !hasCurrentBroadcast(displayedFrame, in: available) { self.displayedFrame = nil }
            pictures = pictures.filter { active.contains($0.key) }
            failedStills.formIntersection(Set(available.compactMap(stillID)))
        }
        .onChange(of: watch.log) { _, _ in updateHeldPicture() }
        .task(id: lastPicture?.until) {
            guard let until = lastPicture?.until,
                  (try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow)))) != nil,
                  let expired = lastPicture, expired.until == until else { return }
            if restored?.matches(expired.id) == true, pictures[expired.id] == nil,
               !availableEntries.contains(where: { $0.broadcasting && previewID($0) == expired.id }) {
                restored = nil
            }
            lastPicture = nil
        }
        .onChange(of: candidate.map(previewID)) { _, id in
            if let id, let next = readyAfterEnd, previewID(next) == id {
                // Commit the ready handoff so an older held picture cannot win
                // again as the replacement's roster entry changes.
                restored = PresentedPicture(chat: chat, id: id)
                selection = roster
                selection.choose(next.id)
            }
            mountGeneration = UUID()
            if live != id { live = nil }
            if reconnecting != id { reconnecting = nil }
            if displayedFrame?.id != id { displayedFrame = nil }
            if cycleArrival?.id != id { cycleArrival = nil }
        }
        .onChange(of: restoredEntry.map(sourceHasEnded)) { _, hasEnded in
            if hasEnded == false, restored?.advancesWhenEnded == false {
                restored?.advancesWhenEnded = true
            }
        }
        .onChange(of: chat) { _, _ in
            restored = nil
            queuedRestore = false
            live = nil
            reconnecting = nil
            cycleHandoff = nil
            displayedFrame = nil
            cycleArrival = nil
            cycleControlsUntil = nil
            cyclePanelAspect = nil
        }
        .onChange(of: showsOverlay) { _, showing in
            if !showing { stopCycling() }
        }
        .onChange(of: putAway) { _, hidden in
            if hidden { stopCycling() }
        }
        .onChange(of: workspace.takeoverAsks, initial: true) { _, asks in
            for ask in asks { watch.readOwner(ask.sessionID) }
        }
        .onChange(of: watch.screenPickerRequests) { _, _ in showPicker() }
        .sheet(item: Bindable(watch).openedUse, onDismiss: { watch.largerViewClosed(directory: directory) }) { opened in
            if opened.id.hasPrefix("shared.") {
                let active = entries.first(where: { $0.id == opened.id })
                if let entry = active ?? endedShared(opened.id) {
                    OCWatchSharedDetail(entry: entry, workspace: workspace, directory: directory,
                                        members: watch.attribution(for: entry).members(in: entry, name: name),
                                        openChat: openMember, knownIssue: workspace.isOnline ? issue(entry) : "The server is offline.",
                                        ended: active == nil,
                                        didPreview: { failures.removeValue(forKey: previewID(entry)) })
                }
            } else {
                OCWatchDetail(sessionID: opened.id, watch: watch, workspace: workspace, serverName: serverName,
                              directory: directory, openChat: openChat,
                              knownIssue: entries.first(where: { $0.id == opened.id }).flatMap(issue),
                              openConversation: openMember,
                              fallbackUse: heldPicture?.entry.use.flatMap { $0.id == opened.id ? $0 : nil })
            }
        }
        .sheet(item: $picking, onDismiss: {
            if let entry = afterPicker { afterPicker = nil; openDetail(entry) }
        }) { picker(selected: $0.selected) }
        #if os(iOS)
        .fullScreenCover(item: Bindable(watch).shownTurn) { turn in
            OCServerChromeScreen(turn: turn, serverName: serverName) { watch.endTurn() }
        }
        #else
        .onChange(of: watch.turn?.id) { _, id in
            if id != nil {
                returns = watch.turn?.ask != nil
                app.tab = .sessions
            } else if returns {
                returns = false
                app.tab = .chat
            }
        }
        #endif
    }

    private struct KeyboardSpace: Equatable {
        var height: CGFloat?
        var tucked = false
    }

    private func trackKeyboardRoom(_ size: CGSize) {
        viewportSize = size
        guard !keyboardVisible else {
            guard let room = keyboardRoom else {
                keyboardRoom = size
                return
            }
            // Folding, rotating or enlarging the window gives the keyboard
            // session a new room. Keep the deliberate tuck only while the room
            // stays the same width and no taller than before the keyboard.
            if abs(size.width - room.width) > 0.5 || size.height > room.height + 0.5 {
                keyboardSpace = KeyboardSpace()
                keyboardRoom = CGSize(width: size.width, height: max(room.height, size.height))
            }
            return
        }
        keyboardRoom = size
    }

    private func previewBounds(active: OCWatchChatBounds.Parts?, origin: OCWatchChatBounds.Parts?) -> OCWatchChatBounds.Parts? {
        // A task in the right pane may be the active conversation, but the
        // floating window and its tuck motion still belong to the chat beside it.
        if dockChatID == nil, active?[.chat] != nil { return active }
        guard var origin, origin[.chat] != nil else { return active?[.chat] != nil ? active : nil }
        let obstructions: [OCWatchChatBounds.Part] = [.rail, .dock, .occlusion]
        for part in obstructions where origin[part] == nil { origin[part] = active?[part] }
        if dockChatID != nil, origin[.pendingDecision] == nil {
            origin[.pendingDecision] = active?[.pendingDecision]
        }
        return origin
    }

    private func previews(in room: OCWatchOverlayRoom, landscape: Bool) -> some View {
        let entry = candidate
        let id = entry.map(previewID)
        let measured = room.pictureArea
        // Keep the panel's footprint through a cycle, even if the next frame
        // has a different aspect. The image fits inside it without stretching.
        let aspect = cyclePanelAspect ?? pictureAspect(id)
        let availableHeight = keyboardVisible ? min(measured.height, keyboardSpace.height ?? measured.height) : measured.height
        let picture = OCWatchPictureSize.fit(aspect: aspect, preferredWidth: preferredWidth(in: room, landscape: landscape),
                                             minimumWidth: minimumWidth(in: room),
                                             room: CGSize(width: measured.width, height: availableHeight))
        let spaceFits = room.fits(picture)
        let keyboardTuck = keyboardVisible && keyboardSpace.tucked
        let fits = spaceFits && !room.hasDecision && !keyboardTuck
        let tucked = putAway || !fits
        // Never borrow space back from a shrinking draft during the same keyboard
        // session. If the composer grows, its live bounds still take precedence.
        let heldHeight = max(keyboardSpace.height ?? measured.height, picture.height + 2 * OCWatchSpot.margin)
        let area = CGRect(x: measured.minX, y: measured.minY, width: measured.width,
                          height: keyboardVisible ? min(measured.height, heldHeight) : measured.height)
        let ownerOpened = id.map { restored?.matches($0, in: chat) == true || cycleHandoff?.originID == $0 } == true
        let hasPicture = workspace.isOnline && entry.map(ready) == true
        let visible = !tucked && (hasPicture || ownerOpened)
        let target = tabTarget
        let requestSession = workspace.isOnline ? pendingRequestSession : nil
        let showTab = tucked && (target != nil || requestSession != nil)
        let typingHeight: CGFloat? = keyboardVisible && visible ? measured.height : nil
        let keyboardCrowded = keyboardVisible && !room.hasDecision && !spaceFits
            && (hasPicture || ownerOpened || keyboardSpace.height != nil)
        let preferredEdge = dockEdge(landscape: landscape)
        let otherEdge: OCWatchEdge = preferredEdge.right ? .left : .right
        let edge = room.tabLane(on: preferredEdge) != nil ? preferredEdge : otherEdge
        let lane = room.tabLane(on: edge)
        let dockFrame = lane.map {
            dockGeometry(in: $0, width: room.tabBounds.width)
                .face(in: $0, edge: edge, heightFraction: dockHeight(landscape: landscape))
                .offsetBy(dx: -area.minX, dy: -area.minY)
        }
        let waitingForRoom = queuedRestore && !fits && target != nil
        let needsAttention = needsYou
        let readyCount = entries.count(where: ready)
        let edges = CGRect(x: room.tabBounds.minX, y: room.messageArea.minY,
                           width: room.tabBounds.width, height: room.messageArea.height)
        return ZStack(alignment: .topLeading) {
            if let entry, room.messageArea.width >= OCWatchMotionGeometry.target {
                let mount = PreviewMount(id: previewID(entry), chat: chat, retry: retry, generation: mountGeneration)
                // Keep the same selected player mounted through a temporary tuck.
                // Its completion can qualify a picture for the tab before there's room to show it.
                float(entry, mount: mount, visible: visible, ownerOpened: ownerOpened, tucked: tucked, dockEdge: edge,
                      landscape: landscape, size: picture, placement: area, dockFrame: dockFrame,
                      edgeBounds: edges.offsetBy(dx: -area.minX, dy: -area.minY), showsTab: showTab,
                      readyCount: readyCount, needsAttention: needsAttention) { actions in
                    if let lane {
                        dockTab(target, lane: lane, width: room.tabBounds.width, edge: edge, landscape: landscape,
                                fits: fits, hasDecision: room.hasDecision, waitingForRoom: waitingForRoom,
                                faceOpacity: actions.faceOpacity, pullChanged: actions.changed, pullReleased: actions.released)
                    }
                }
                    .task(id: PreviewDeadline(mount: mount, reconnecting: reconnecting == mount.id,
                                               ownerOpened: ownerOpened, online: workspace.isOnline)) {
                        let timeout = ownerOpened ? 5 : reconnecting == previewID(entry) ? 12 : 7
                        guard workspace.isOnline, entry.screen != nil, entry.use?.isOver != true,
                              failures[previewID(entry)] == nil, !self.ready(entry),
                              (try? await Task.sleep(for: .seconds(timeout))) != nil,
                              workspace.isOnline, owns(mount), !self.ready(entry) else { return }
                        failed(entry, reconnecting == previewID(entry) ? "Lost contact with the screen."
                               : "Couldn’t connect to the screen.")
                    }
            } else if showTab, let lane {
                dockTab(target, lane: lane, width: room.tabBounds.width, edge: edge, landscape: landscape,
                        fits: fits, hasDecision: room.hasDecision, waitingForRoom: waitingForRoom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: typingHeight, initial: true) { _, height in
            if let height { keyboardSpace.height = min(height, keyboardSpace.height ?? height) }
        }
        .onChange(of: keyboardCrowded, initial: true) { _, tooSmall in
            if tooSmall { keyboardSpace.tucked = true }
        }
        .onChange(of: fits) { _, fits in
            if fits { queuedRestore = false }
        }
    }

    private var loadStills: some View {
        // Check one attachment at a time; only its decoded pixels count, never the
        // presence of the attachment in a message. No inactive live feeds are opened.
        ZStack {
            if let entry = availableEntries.filter(needsStill).max(by: {
                (stillID($0)?.received ?? .distantPast) < (stillID($1)?.received ?? .distantPast)
            }),
               let identity = stillID(entry), let picture = entry.use?.picture {
                OCWatchImage(picture: picture, identity: identity, client: workspace.client, pixels: 960) { image in
                    guard availableEntries.contains(where: { stillID($0) == identity }) else { return }
                    if let image {
                        // A new attachment isn't a new surface. Keep the previous
                        // decoded frame until its replacement is ready to paint.
                        pictures[previewID(entry)] = DecodedStill(id: identity, image: image)
                        remember(image, of: entry, received: identity.received)
                        if picked == previewID(entry) { clearChoice() }
                        if cycleTarget.map(previewID) == previewID(entry) { finishCycle(at: entry) }
                    } else {
                        failedStills.insert(identity)
                        failedChoice(entry)
                        if let handoff = cycleHandoff, handoff.target == previewID(entry) { cycle(handoff.direction) }
                    }
                }
                .id(identity)
            }
        }
        .frame(width: 1, height: 1)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func needsStill(_ entry: OCWatchRoster.Entry) -> Bool {
        guard let still = stillID(entry), !failedStills.contains(still) else { return false }
        return pictures[previewID(entry)]?.id != still
    }

    private func dockEdge(landscape: Bool) -> OCWatchEdge {
        (landscape ? landscapeRight : portraitRight) ? .right : .left
    }

    private func setDock(_ edge: OCWatchEdge, height: Double, landscape: Bool) {
        if landscape { landscapeRight = edge.right; landscapeHeight = height }
        else { portraitRight = edge.right; portraitHeight = height }
    }

    private func dockHeight(landscape: Bool) -> Double {
        landscape ? landscapeHeight : portraitHeight
    }

    private func dockGeometry(in lane: CGRect, width: CGFloat) -> OCWatchDockGeometry {
        OCWatchDockGeometry(room: CGSize(width: width, height: lane.height),
                            length: min(lane.height, OCWatchDockGeometry.tabHeight))
    }

    private func dockTab(_ entry: OCWatchRoster.Entry?, lane: CGRect, width: CGFloat, edge: OCWatchEdge,
                         landscape: Bool, fits: Bool, hasDecision: Bool, waitingForRoom: Bool,
                         faceOpacity: Double = 1,
                         pullChanged: @escaping (OCWatchEdgePull?) -> Void = { _ in },
                         pullReleased: @escaping (OCWatchEdgePull, Bool) -> Void = { _, _ in }) -> some View {
        OCWatchDockTab(room: CGSize(width: width, height: lane.height), edge: edge,
                       heightFraction: dockHeight(landscape: landscape),
                       name: entry.map(name) ?? "Watch", count: entries.count(where: ready),
                       waiting: needsYou, restore: { restoreFromArrow(fits: fits, hasDecision: hasDecision) },
                       move: { edge, height in
            setDock(edge, height: height, landscape: landscape)
        }, length: min(lane.height, OCWatchDockGeometry.tabHeight), canPullOut: putAway,
                       queued: waitingForRoom, queuedForDecision: hasDecision, faceOpacity: faceOpacity,
                       pullChanged: pullChanged, pullReleased: { pull, restores in pullReleased(pull, restores && fits) })
        .offset(x: lane.minX, y: lane.minY)
    }

    private func restoreFromArrow(fits: Bool, hasDecision: Bool) {
        if let target = tabTarget {
            // If the composer or a card is in the way, the normal fit check
            // keeps this tucked until the picture has room. Never open a sheet.
            clearChoice()
            stopCycling()
            // Restore the source named by the tab, even when it's already a
            // held picture. Only advance automatically if a shown source ends.
            restored = PresentedPicture(chat: chat, id: previewID(target), advancesWhenEnded: !sourceHasEnded(target))
            queuedRestore = !fits
            putAway = false
            if !fits, !keyboardVisible || hasDecision {
                AccessibilityNotification.Announcement(hasDecision
                    ? String(localized: "The picture will open after you answer.")
                    : String(localized: "The picture will open when there’s room.")).post()
            }
            #if os(iOS)
            if keyboardVisible, !fits, !hasDecision {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            #endif
            return
        }
        if workspace.isOnline, let session = pendingRequestSession {
            openMember(session)
        }
    }

    private func remember(_ image: CGImage, of entry: OCWatchRoster.Entry, received: Date) {
        guard received >= (heldPicture?.received ?? .distantPast) else { return }
        let id = previewID(entry)
        let previous = heldPicture.flatMap { $0.id == id ? $0 : nil }
        guard let current = availableEntries.first(where: { previewID($0) == id }) ?? previous?.entry else { return }
        let until = current.use.flatMap { $0.isOver ? $0.changedAt.addingTimeInterval(OCWatchLog.pictureHold) : nil }
            ?? previous?.until
        lastPicture = HeldPicture(id: id, entry: current, image: image, received: received, until: until)
    }

    private func updateHeldPicture() {
        guard var held = lastPicture, held.id.scope == workspace.api.scopeID else { return }
        if wasDeleted(held) {
            if restored?.matches(held.id) == true { restored = nil }
            lastPicture = nil
            return
        }
        if let current = availableEntries.first(where: { previewID($0) == held.id }) {
            held.entry = current
            if let use = current.use, use.isOver {
                held.until = use.changedAt.addingTimeInterval(OCWatchLog.pictureHold)
            } else if current.screen == nil || current.broadcasting {
                held.until = nil
            } else if held.until == nil {
                held.until = .now.addingTimeInterval(OCWatchLog.pictureHold)
            }
        } else {
            if var use = held.entry.use, !use.isOver, workspace.isOnline {
                use.phase = .finished
                held.entry.use = use
            }
            held.entry.broadcasting = false
            held.entry.mayOpen = false
            if held.until == nil { held.until = .now.addingTimeInterval(OCWatchLog.pictureHold) }
        }
        lastPicture = held
    }

    private func retryPreview(_ entry: OCWatchRoster.Entry) {
        failures.removeValue(forKey: previewID(entry))
        if let still = stillID(entry) { failedStills.remove(still) }
        retry += 1
    }

    private func float<Dock: View>(_ entry: OCWatchRoster.Entry, mount: PreviewMount, visible: Bool, ownerOpened: Bool,
                                  tucked: Bool, dockEdge: OCWatchEdge, landscape: Bool, size: CGSize, placement: CGRect,
                                  dockFrame: CGRect?, edgeBounds: CGRect, showsTab: Bool, readyCount: Int, needsAttention: Bool,
                                  @ViewBuilder dock: @escaping (OCWatchDockActions) -> Dock) -> some View {
        let id = mount.id
        let remembered = imageForPresentation(id)
        let picture = entry.screen == nil ? remembered : nil
        let count = entries.count(where: ready)
        let attention = Set(entries.flatMap(\.attention))
        let hasChoices = workspace.isOnline && entries.count > 1 && (ready(entry) || remembered != nil)
        let switches = hasChoices || entry.screen != nil
            ? OCWatchSwitches(name: name(entry), count: count, canCycle: hasChoices,
                              attention: attention.sorted().map(name),
                              openAttention: {
                                  if attention.count == 1, let id = attention.first { openMember(id) }
                                  else { showPicker(displaying: entry.id) }
                              }, choose: { showPicker(displaying: entry.id) }, cycle: cycle)
            : nil
        return OCWatchFloat(size: size, placement: placement, visible: visible, tucked: tucked, dockEdge: dockEdge, dockFrame: dockFrame,
                            edgeBounds: edgeBounds, showsTab: showsTab, manualTuck: putAway,
                            readyCount: readyCount, needsAttention: needsAttention,
                            tuckAt: { edge in
                                setDock(edge, height: dockHeight(landscape: landscape), landscape: landscape)
                                putAway = true
                            }, cycle: hasChoices && visible ? cycle : nil, dock: dock) { moving in
            OCWatchCard(entry: entry, name: name(entry), watch: watch, workspace: workspace, serverName: serverName,
                        directory: directory, width: size.width, height: size.height, identity: watch.attribution(for: entry),
                        switches: switches, visible: visible || moving, thumbnail: picture,
                        ownerOpened: ownerOpened || moving, tucked: tucked, ended: ended(entry),
                        lastPicture: remembered,
                        connectionFailure: failures[id],
                        revealThrough: cycleControlsUntil,
                        retryPreview: { retryPreview(entry) },
                        didCapture: { image in
                            guard owns(mount) else { return }
                            displayedFrame = CycleFrame(id: id, entry: entry, image: image)
                            if cycleArrival?.id == id { cycleArrival = nil }
                            remember(image, of: entry, received: .now)
                        },
                        open: { openDetail(entry) }, openPicker: { showPicker(displaying: entry.id) },
                        hide: {
                            putAway = true
                        },
                        openChat: { if let use = entry.use { openChat(use) } },
                        didPreview: { ready in
                            guard owns(mount) else { return }
                            if ready {
                                live = id
                                resumeLive = id
                                reconnecting = nil
                                failures.removeValue(forKey: id)
                                selection = roster
                                selection.choose(entry.id)
                                clearChoice()
                            } else if live == id {
                                live = nil
                                reconnecting = id
                            }
                        }, didFail: { reason in
                            if owns(mount), reconnecting != id { failed(entry, reason) }
                        })
                .id(mount)
        }
    }

    private struct PreviewMount: Hashable {
        let id: OCWatchPreviewID
        let chat: String
        let retry: Int
        let generation: UUID
    }

    private func owns(_ mount: PreviewMount) -> Bool {
        chat == mount.chat && retry == mount.retry && mountGeneration == mount.generation
            && candidate.map(previewID) == mount.id
    }

    private func failed(_ entry: OCWatchRoster.Entry, _ reason: String) {
        guard entries.contains(where: { previewID($0) == previewID(entry) }) else { return }
        failures[previewID(entry)] = reason
        if resumeLive == previewID(entry) { resumeLive = nil }
        failedChoice(entry)
    }

    private func failedChoice(_ entry: OCWatchRoster.Entry) {
        if picked == previewID(entry) {
            clearChoice()
            openDetail(entry)
        }
    }

    private struct PreviewDeadline: Hashable {
        let mount: PreviewMount
        let reconnecting: Bool
        let ownerOpened: Bool
        let online: Bool
    }

    private struct PresentedPicture: Equatable {
        let chat: String
        let id: OCWatchPreviewID
        var advancesWhenEnded = true

        func matches(_ current: OCWatchPreviewID, in chat: String? = nil) -> Bool {
            (chat == nil || chat == self.chat) && id == current
        }
    }

    private struct HeldPicture {
        let id: OCWatchPreviewID
        var entry: OCWatchRoster.Entry
        let image: CGImage
        let received: Date
        var until: Date?
    }

    private struct DecodedStill {
        let id: OCWatchStillID
        let image: CGImage
    }

    private struct CycleFrame {
        let id: OCWatchPreviewID
        let entry: OCWatchRoster.Entry
        let image: CGImage

        func matches(_ current: OCWatchRoster.Entry) -> Bool {
            entry.use?.id == current.use?.id && entry.use?.surfaceBeganWith == current.use?.surfaceBeganWith
        }
    }

    private func hasCurrentBroadcast(_ frame: CycleFrame, in entries: [OCWatchRoster.Entry]) -> Bool {
        entries.contains { previewID($0) == frame.id && $0.broadcasting && frame.matches($0) }
    }

    /// Cycle changes what is being prepared, not what the float is showing.
    private struct CycleHandoff {
        let chat: String
        let origin: OCWatchRoster.Entry
        let originID: OCWatchPreviewID
        let image: CGImage?
        let started: Date
        var order: [String]
        var target: OCWatchPreviewID
        var direction: Int
        var attempt = UUID()
        var skipped: Set<OCWatchPreviewID> = []
    }

    private func imageForPresentation(_ id: OCWatchPreviewID) -> CGImage? {
        if let picture = pictures[id] { return picture.image }
        if let cycleHandoff, cycleHandoff.originID == id, let image = cycleHandoff.image,
           !cycleOriginWasDeleted(cycleHandoff) { return image }
        if let held = heldPicture, held.id == id { return held.image }
        if let cycleArrival, cycleArrival.id == id, hasCurrentBroadcast(cycleArrival, in: entries) {
            return cycleArrival.image
        }
        return nil
    }

    private func pictureAspect(_ id: OCWatchPreviewID?) -> CGFloat {
        id.flatMap(imageForPresentation).map { CGFloat($0.width) / CGFloat($0.height) } ?? 1.6
    }

    private func cycleOriginWasDeleted(_ handoff: CycleHandoff) -> Bool {
        guard let session = handoff.origin.use?.id, let deleted = watch.log.recentDeletions[session] else { return false }
        return deleted >= handoff.started
    }

    private func clearChoice() {
        picked = nil
    }

    private var cycleTarget: OCWatchRoster.Entry? {
        guard let handoff = cycleHandoff, handoff.chat == chat, !putAway, workspace.isOnline, showsOverlay else { return nil }
        return entries.first { previewID($0) == handoff.target && canCycleTo($0) }
    }

    private func canCycleTo(_ entry: OCWatchRoster.Entry) -> Bool {
        !ended(entry) && canPreview(entry) && issue(entry) == nil
    }

    private func cycle(_ direction: Int) {
        guard !putAway, workspace.isOnline, showsOverlay, let origin = cycleHandoff?.origin ?? candidate else {
            cycleHandoff = nil
            return
        }
        let originID = previewID(origin)
        let roster = roster
        let known = cycleHandoff?.order ?? roster.ids
        let order = known + roster.ids.filter { !known.contains($0) }
        guard !order.isEmpty else { cycleHandoff = nil; return }
        let anchor = cycleHandoff?.target.entry ?? origin.id
        let anchorIndex = order.firstIndex(of: anchor)
        let start = anchorIndex ?? roster.selected.flatMap { order.firstIndex(of: $0) } ?? 0
        let step = direction < 0 ? order.count - 1 : 1
        let attempts = anchorIndex == nil ? order.count : order.count - 1
        for distance in 0..<attempts {
            let key = order[(start + step * (distance + 1)) % order.count]
            if key == origin.id {
                if entries.contains(where: { $0.id == key && canCycleTo($0) }) { break }
                continue
            }
            guard let next = entries.first(where: { $0.id == key && canCycleTo($0)
                && cycleHandoff?.skipped.contains(previewID($0)) != true }) else { continue }
            clearChoice()
            let id = previewID(next)
            if cyclePanelAspect == nil { cyclePanelAspect = pictureAspect(originID) }
            if ready(next) {
                finishCycle(at: next)
                return
            }
            if var handoff = cycleHandoff {
                handoff.target = id
                handoff.order = order
                handoff.direction = direction
                handoff.attempt = UUID()
                cycleHandoff = handoff
            } else {
                let original = imageForPresentation(originID) ?? displayedFrame.flatMap {
                    live == originID && $0.id == originID && $0.matches(origin) ? $0.image : nil
                }
                restored = PresentedPicture(chat: chat, id: originID)
                cycleHandoff = CycleHandoff(chat: chat, origin: origin, originID: originID, image: original,
                                             started: .now, order: order, target: id, direction: direction)
            }
            return
        }
        cycleHandoff = nil
    }

    private func finishCycle(at entry: OCWatchRoster.Entry) {
        let id = previewID(entry)
        cycleHandoff = nil
        clearChoice()
        restored = PresentedPicture(chat: chat, id: id)
        selection = roster
        selection.choose(entry.id)
        if resumeLive != id { resumeLive = nil }
        cycleControlsUntil = .now.addingTimeInterval(3)
    }

    private var cycleLoader: some View {
        ZStack {
            if let attempt = cycleHandoff?.attempt, let entry = cycleTarget, entry.broadcasting {
                let id = previewID(entry)
                OCWatchCycleLoader(entry: entry, workspace: workspace, directory: directory) { image in
                    guard cycleHandoff?.attempt == attempt, cycleTarget.map(previewID) == id else { return }
                    cycleArrival = CycleFrame(id: id, entry: entry, image: image)
                    remember(image, of: entry, received: .now)
                    finishCycle(at: entry)
                } didFail: { reason in
                    skipCycleTarget(attempt, reason: reason)
                }
                .id(attempt)
            }
        }
        .frame(width: 160, height: 100)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: cycleTarget?.broadcasting == true ? cycleHandoff?.attempt : nil) {
            guard cycleTarget?.broadcasting == true, let attempt = cycleHandoff?.attempt,
                  (try? await Task.sleep(for: .seconds(7))) != nil else { return }
            // A connected player may not have produced a snapshot yet; don't
            // blacklist it on this evidence alone. The next cycle can retry.
            skipCycleTarget(attempt)
        }
    }

    private func skipCycleTarget(_ attempt: UUID, reason: String? = nil) {
        guard var handoff = cycleHandoff, handoff.attempt == attempt else { return }
        if let reason, cycleTarget?.screen != nil { failures[handoff.target] = reason }
        handoff.skipped.insert(handoff.target)
        cycleHandoff = handoff
        cycle(handoff.direction)
    }

    private func stopCycling() {
        cycleHandoff = nil
        cycleControlsUntil = nil
        cyclePanelAspect = nil
    }

    private func choose(_ entry: OCWatchRoster.Entry) {
        stopCycling()
        restored = nil
        let deliberateDetail = app.tab == .sessions || issue(entry) != nil || putAway
        if deliberateDetail {
            clearChoice()
            if picking != nil { afterPicker = entry }
            else { openDetail(entry) }
        } else {
            selection = roster
            selection.choose(entry.id)
            if resumeLive != previewID(entry) { resumeLive = nil }
            picked = ready(entry) ? nil : previewID(entry)
        }
        picking = nil
    }

    private func openDetail(_ entry: OCWatchRoster.Entry) {
        openShared = entry.screen == nil ? nil : entry
        watch.opened = entry.screen == nil ? entry.use?.id : entry.id
    }

    private func endedShared(_ id: String) -> OCWatchRoster.Entry? {
        guard var entry = openShared, entry.id == id else { return nil }
        entry.broadcasting = false
        entry.mayOpen = false
        return entry
    }

    private func showPicker(displaying entry: String? = nil) {
        guard picking == nil else { return }
        // Opening the sheet suspends the preview. Remember what was on screen
        // first, even if Watch temporarily picked it over an unavailable choice.
        picking = OCWatchPickerPresentation(displayed: entry ?? candidate?.id, preferred: roster.selected)
    }

    private func picker(selected: String?) -> some View {
        let entries = entries
        let rows = roster.ids.compactMap { id -> OCWatchChoice? in
            guard let entry = entries.first(where: { $0.id == id }) else { return nil }
            let identity = watch.attribution(for: entry)
            let status: String
            if let failure = issue(entry) { status = failure }
            else if !ready(entry) { status = "Waiting for a picture" }
            else if entry.screen != nil { status = "Live view" }
            else if let use = entry.use {
                status = use.compactStep?.text ?? watch.subtitle(use, waiting: false, serverName: serverName)
            } else { return nil }
            return OCWatchChoice(id: id, name: name(entry), status: status, waiting: !entry.attention.isEmpty,
                                 members: entry.screen == nil ? [] : identity.members(in: entry, name: name),
                                 lastUsedBy: identity.spoken)
        }
        return OCWatchPicker(rows: rows, selected: selected, close: { picking = nil },
                             openChat: openMember) { id in
            if let entry = entries.first(where: { $0.id == id }) { choose(entry) }
        }
    }

    private func openMember(_ id: String) {
        picking = nil
        watch.opened = nil
        Task {
            if workspace.activeID != id { await workspace.open(id) }
            if workspace.activeID == id { app.showLatest() }
        }
    }

    private func root(of use: OCWatchUse) -> String { watch.owners[use.id]?.rootID ?? use.id }
    private func isShown(_ id: String) -> Bool { workspace.activeID == id || workspace.shownOrigin?.id == id }

    private func openChat(_ use: OCWatchUse) {
        watch.opened = nil
        let id = root(of: use)
        Task {
            if !isShown(id) { await workspace.open(id) }
            if isShown(id) { app.showLatest() }
        }
    }
}

private struct OCWatchDockActions {
    let faceOpacity: Double
    let changed: (OCWatchEdgePull?) -> Void
    let released: (OCWatchEdgePull, Bool) -> Void
}

/// Only this overlay owns pointer and presentation state. The chat never sees an intermediate position.
private struct OCWatchFloat<Card: View, Dock: View>: View {
    let size: CGSize
    let placement: CGRect
    let visible: Bool
    let tucked: Bool
    let dockEdge: OCWatchEdge
    let dockFrame: CGRect?
    let edgeBounds: CGRect
    let showsTab: Bool
    let manualTuck: Bool
    let readyCount: Int
    let needsAttention: Bool
    let tuckAt: (OCWatchEdge) -> Void
    let cycle: (@MainActor @Sendable (Int) -> Void)?
    let dock: (OCWatchDockActions) -> Dock
    let card: (Bool) -> Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("unbound.watch.place.x") private var x: Double?
    @AppStorage("unbound.watch.place.y") private var y: Double?
    @State private var flight: OCWatchMotionFlight?
    @State private var edgePull: OCWatchEdgePull?
    @State private var release: Release?
    @State private var fadesOut = false
    @GestureState private var dragActive = false
    @State private var drag: Drag?
    @State private var tuckFeedback = 0

    private struct Drag {
        let start: CGPoint
        var stroke: OCWatchStroke
        var point: CGPoint
    }

    private struct Release {
        let point: CGPoint
        let velocity: CGSize
    }

    var body: some View {
        GeometryReader { room in
            let geometry = OCWatchMotionGeometry(room: placement.size, window: size, edgeBounds: edgeBounds)
            let moving = !reduceMotion && (flight != nil || edgePull != nil)
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(paused: flight == nil)) { _ in
                    surface(geometry, now: ProcessInfo.processInfo.systemUptime, moving: moving)
                        .offset(x: placement.minX, y: placement.minY)
                }
                #if os(macOS)
                .focusable(visible && cycle != nil)
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                    guard let cycle else { return .ignored }
                    cycle(press.key == .leftArrow ? -1 : 1)
                    return .handled
                }
                #endif
                .allowsHitTesting(visible && !tucked)
                .accessibilityHidden(!visible || tucked)
                if dockFrame != nil {
                    // The button retains its own hit region and accessibility frame
                    // while the animated surface supplies its moving face.
                    dock(OCWatchDockActions(faceOpacity: moving ? 0 : 1,
                                           changed: { pull in updatePull(pull, in: geometry) },
                                           released: { pull, restores in endPull(pull, restores: restores, in: geometry) }))
                        .opacity(showsTab ? 1 : 0)
                        .animation(reduceMotion ? .easeOut(duration: 0.16) : nil, value: showsTab)
                        .allowsHitTesting(showsTab)
                        .accessibilityHidden(!showsTab)
                }
            }
            .frame(width: room.size.width, height: room.size.height, alignment: .topLeading)
            // AppKit must not infer a single control from the union of the
            // parked picture and the edge tab.
            .accessibilityElement(children: .contain)
            .onChange(of: tucked) { wasTucked, isTucked in
                let now = ProcessInfo.processInfo.systemUptime
                let current = flight?.point(at: now)
                let velocity = flight?.velocity(at: now) ?? .zero
                let released = release
                fadesOut = reduceMotion && isTucked
                release = nil
                edgePull = nil
                drag = nil
                if wasTucked && !isTucked {
                    fly(from: released?.point ?? current ?? parked(in: geometry), to: saved(in: geometry),
                        velocity: released?.velocity ?? velocity, tucking: false)
                } else if manualTuck, showsTab, dockFrame != nil {
                    fly(from: released?.point ?? current ?? saved(in: geometry), to: parked(in: geometry),
                        velocity: released?.velocity ?? velocity, tucking: true)
                } else {
                    flight = nil
                }
            }
            .onChange(of: placement) { _, _ in
                guard drag != nil || edgePull != nil || release != nil || flight != nil else { return }
                drag = nil
                edgePull = nil
                release = nil
                flight = nil
            }
            .onChange(of: dockFrame) { _, _ in
                if tucked, let flight, flight.to != parked(in: geometry) { self.flight = nil }
            }
            .onChange(of: reduceMotion) { _, quiet in
                if quiet {
                    edgePull = nil
                    release = nil
                    flight = nil
                }
            }
        }
        .task(id: flight?.started) {
            guard let active = flight,
                  (try? await Task.sleep(for: .seconds(OCWatchMotionFlight.duration))) != nil,
                  flight?.started == active.started else { return }
            flight = nil
        }
        .task(id: fadesOut) {
            guard fadesOut, (try? await Task.sleep(for: .milliseconds(160))) != nil else { return }
            fadesOut = false
        }
        .sensoryFeedback(.impact(weight: .light), trigger: tuckFeedback)
    }

    private func surface(_ geometry: OCWatchMotionGeometry, now: TimeInterval, moving: Bool) -> some View {
        let p = position(in: geometry, at: now)
        let panel = geometry.visiblePortion(of: p, tabHeight: dockFrame?.height ?? OCWatchDockGeometry.tabHeight)
        let progress = unit((size.width - panel.width) / max(1, size.width - OCWatchMotionGeometry.strip))
        let reveal = unit((progress - 0.72) / 0.28)
        let outer = OCWatchMotionGeometry.corner * (1 - progress)
        let inner = OCWatchMotionGeometry.corner + (OCWatchMotionGeometry.tabCorner - OCWatchMotionGeometry.corner) * progress
        let squeezedEdge: OCWatchEdge = panel.minX > p.x ? .left : .right
        let clip = UnevenRoundedRectangle(topLeadingRadius: squeezedEdge.right ? inner : outer,
                                          bottomLeadingRadius: squeezedEdge.right ? inner : outer,
                                          bottomTrailingRadius: squeezedEdge.right ? outer : inner,
                                          topTrailingRadius: squeezedEdge.right ? outer : inner,
                                          style: .continuous)
        return card((moving || fadesOut) && tucked)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: geometry.window.width, height: geometry.window.height)
            .offset(x: p.x - panel.minX, y: p.y - panel.minY)
            .opacity(1 - reveal)
            .frame(width: panel.width, height: panel.height, alignment: .topLeading)
            .overlay {
                if reveal > 0 {
                    OCWatchDockFace(edge: squeezedEdge, count: readyCount, waiting: needsAttention)
                        .opacity(reveal).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .clipShape(clip)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.19 : 0.14), radius: 17, y: 7)
            .opacity(!tucked || moving ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : nil, value: tucked)
            .highPriorityGesture(watchGesture(in: geometry))
            .onChange(of: dragActive) { _, active in
                if !active { cancelDrag(in: geometry) }
            }
            .offset(x: panel.minX, y: panel.minY)
    }

    private func watchGesture(in geometry: OCWatchMotionGeometry) -> some Gesture {
        // The parent's high-priority drag must compete inside SwiftUI's gesture tree.
        // A separate native recognizer can move the card and still let its button fire.
        DragGesture(minimumDistance: OCWatchMotionGeometry.dragThreshold, coordinateSpace: .global)
            .updating($dragActive) { _, active, _ in active = true }
            .onChanged { changeDrag($0, in: geometry) }
            .onEnded { endDrag($0, in: geometry) }
    }

    private func changeDrag(_ value: DragGesture.Value, in geometry: OCWatchMotionGeometry) {
        let time = value.time.timeIntervalSinceReferenceDate
        if drag == nil {
            let point = position(in: geometry, at: ProcessInfo.processInfo.systemUptime)
            let start = OCWatchStroke.Sample(point: value.startLocation, time: time)
            flight = nil
            drag = Drag(start: start.point, stroke: .init(origin: point, start: start), point: point)
        }
        move(.init(point: value.location, time: time), in: geometry)
    }

    private func endDrag(_ value: DragGesture.Value, in geometry: OCWatchMotionGeometry) {
        changeDrag(value, in: geometry)
        guard let drag else { return }
        self.drag = nil
        if !drag.stroke.moved {
            fly(from: drag.point, to: saved(in: geometry), velocity: .zero, tucking: false)
            return
        }
        let velocity = drag.stroke.velocity
        let goal = geometry.release(at: drag.point, velocity: velocity, reduceMotion: reduceMotion)
        if let edge = goal.edge {
            release = Release(point: drag.point, velocity: velocity)
            tuckFeedback += 1
            tuckAt(edge)
        } else {
            let spot = OCWatchSpot(origin: goal.point, of: geometry.window, in: geometry.room)
            x = spot.x
            y = spot.y
            fly(from: drag.point, to: goal.point, velocity: velocity, tucking: false)
        }
    }

    private func cancelDrag(in geometry: OCWatchMotionGeometry) {
        guard let drag else { return }
        self.drag = nil
        fly(from: drag.point, to: saved(in: geometry), velocity: .zero, tucking: false)
    }

    private func move(_ sample: OCWatchStroke.Sample, in geometry: OCWatchMotionGeometry) {
        guard var drag else { return }
        let delta = CGSize(width: sample.point.x - drag.start.x, height: sample.point.y - drag.start.y)
        drag.stroke.append(sample, from: drag.start)
        drag.point = geometry.dragged(from: drag.stroke.origin, by: delta)
        self.drag = drag
    }

    private func fly(from: CGPoint, to: CGPoint, velocity: CGSize, tucking: Bool) {
        flight = !reduceMotion && (from != to || velocity != .zero)
            ? OCWatchMotionFlight(from: from, to: to, velocity: velocity,
                                  started: ProcessInfo.processInfo.systemUptime, tucking: tucking)
            : nil
    }

    private func updatePull(_ pull: OCWatchEdgePull?, in geometry: OCWatchMotionGeometry) {
        guard !reduceMotion else { return }
        if let pull {
            flight = nil
            edgePull = pull
        } else if let previous = edgePull {
            edgePull = nil
            fly(from: pulled(previous, in: geometry), to: parked(in: geometry),
                velocity: .zero, tucking: true)
        }
    }

    private func endPull(_ pull: OCWatchEdgePull, restores: Bool, in geometry: OCWatchMotionGeometry) {
        guard !reduceMotion, let previous = edgePull else { return }
        edgePull = nil
        if restores {
            release = Release(point: pulled(pull, in: geometry), velocity: pull.velocity)
        } else {
            fly(from: pulled(previous, in: geometry), to: parked(in: geometry), velocity: .zero, tucking: true)
        }
    }

    private func parked(in geometry: OCWatchMotionGeometry) -> CGPoint {
        dockFrame.map { geometry.edgeOrigin(dockEdge, tab: $0) }
            ?? geometry.tucked(dockEdge, y: saved(in: geometry).y)
    }

    private func pulled(_ pull: OCWatchEdgePull, in geometry: OCWatchMotionGeometry) -> CGPoint {
        let start = parked(in: geometry)
        return CGPoint(x: start.x + pull.translation.width, y: start.y + pull.translation.height)
    }

    private func position(in geometry: OCWatchMotionGeometry, at now: TimeInterval) -> CGPoint {
        if let drag { return drag.point }
        if let edgePull, tucked { return pulled(edgePull, in: geometry) }
        let resting = tucked && !reduceMotion ? parked(in: geometry) : saved(in: geometry)
        let p = flight?.point(at: now) ?? resting
        let left = geometry.tucked(.left, y: 0).x
        let right = geometry.tucked(.right, y: 0).x
        return CGPoint(x: min(max(p.x, left), right), y: p.y)
    }

    private func saved(in geometry: OCWatchMotionGeometry) -> CGPoint {
        let spot: OCWatchSpot
        if let x, let y { spot = OCWatchSpot(x: x, y: y) }
        else {
            spot = OCWatchSpot(x: 1, y: 1)
        }
        return spot.origin(of: geometry.window, in: geometry.room)
    }

    private func unit(_ value: CGFloat) -> CGFloat { min(1, max(0, value)) }
}

/// VoiceOver can't drag, so it gets the corners by name.
private struct OCWatchCorners: ViewModifier {
    let hide: () -> Void
    @AppStorage("unbound.watch.place.x") private var x: Double?
    @AppStorage("unbound.watch.place.y") private var y: Double?

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: "Put away at the edge") { hide() }
            .accessibilityAction(named: "Move to top left") { move(0, 0) }
            .accessibilityAction(named: "Move to top right") { move(1, 0) }
            .accessibilityAction(named: "Move to bottom left") { move(0, 1) }
            .accessibilityAction(named: "Move to bottom right") { move(1, 1) }
    }

    private func move(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }
}

extension OCWatch {
    struct Opened: Identifiable { let id: String }

    var openedUse: Opened? {
        get { opened.map(Opened.init) }
        set { opened = newValue?.id }
    }

    var shownTurn: OCServerChromeTurn? {
        get { turn }
        set { if newValue == nil { endTurn() } }
    }

    func name(of use: OCWatchUse) -> String { owners[use.id]?.name ?? "Conversation" }

    func subtitle(_ use: OCWatchUse, waiting: Bool, serverName: String) -> String {
        switch use.phase {
        case .stopping: return "Stopping"
        case .finished: return "Finished"
        case .stopped(let words), .paused(let words): return words
        case .working:
            if waiting { return "Needs you" }
            return switch use.place {
            case .mac(let name): "Working on \(name ?? "your Mac")"
            case .macChrome: "Using Chrome on your Mac"
            case .serverChrome: "Using Chrome on \(serverName)"
            }
        }
    }

    /// The conversation or its worker asked the owner something, and works on once it has an answer.
    func waits(_ use: OCWatchUse, in workspace: OCWorkspace) -> Bool {
        use.phase == .working && (workspace.taskDecisionOwners.contains(use.id)
            || ask(of: use, in: workspace) != nil)
    }

    /// What it needs the owner to do on the server's screen.
    func ask(of use: OCWatchUse, in workspace: OCWorkspace) -> OCTakeoverAsk? {
        workspace.takeoverAsks.first { $0.belongs(to: use.id) }
    }
}

private enum OCWatchAccess: Equatable {
    case control(OCServerScreen), viewOnly

    init(_ place: OCWatchPlace) {
        if place == .serverChrome { self = .control(.chrome) }
        else { self = .viewOnly }
    }

    var controller: OCServerScreen? {
        if case .control(let screen) = self { return screen }
        return nil
    }
}

private extension OCWatchRoster.Entry {
    var access: OCWatchAccess? {
        switch screen {
        case .chrome: .control(.chrome)
        case .desktop: .control(.desktop)
        case .studio, .mac: .viewOnly
        case nil: use.map { OCWatchAccess($0.place) }
        }
    }

    func requests(_ asks: [OCTakeoverAsk]) -> [OCTakeoverAsk] {
        guard let controller = access?.controller else { return [] }
        return asks.filter { ask in
            ask.screen == controller && (screen == nil
                ? sessions.contains(where: ask.belongs(to:))
                : attention.contains(ask.sessionID))
        }
    }
}

private struct OCWatchAccessRow: View {
    let id: String
    var compact = false
    var available = true
    var takeOver: (() -> Void)? = nil
    var requests: [OCTakeoverAsk] = []
    var requestName: (OCTakeoverAsk) -> String = { $0.title }
    var chooseRequest: ((OCTakeoverAsk) -> Void)? = nil
    var pictureStatus: String? = nil
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let takeOver {
            HStack(spacing: 4) {
                Button(action: takeOver) {
                    takeOverFace
                }
                .buttonStyle(.plain)
                .disabled(!available)
                .opacity(available ? 1 : 0.45)
                .accessibilityIdentifier(id)
                if requests.count > 1, let chooseRequest {
                    Menu {
                        ForEach(requests) { ask in
                            Button(requestName(ask)) { chooseRequest(ask) }
                        }
                    } label: {
                        helpRequestFace
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                    .disabled(!available)
                    .accessibilityLabel("Choose who to help")
                    .accessibilityIdentifier("watch.helpRequest")
                }
            }
        } else {
            statusFace
                .allowsHitTesting(false)
                .accessibilityIdentifier(pictureStatus == nil ? "watch.viewOnly" : "watch.picture-status")
        }
    }

    @ViewBuilder private var takeOverFace: some View {
        let text = Text("Take over")
            .font((compact ? Font.caption : .body).weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(compact ? Color.primary : palette.primaryButtonForeground)
            .lineLimit(compact ? 1 : nil)
            .minimumScaleFactor(compact ? 0.85 : 1)
            .padding(.horizontal, compact ? 10 : 18).padding(.vertical, compact ? 3 : 6)
            .frame(maxWidth: compact ? 82 : .infinity, minHeight: compact ? 26 : 44)
        if compact {
            text
                .glassEffect(.regular.interactive(), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        } else {
            text
                .background(palette.primaryButtonBackground, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder private var helpRequestFace: some View {
        let icon = Image(systemName: "person.2").font(.subheadline.weight(.semibold))
            .foregroundStyle(compact ? Color.primary : palette.ink)
            .frame(width: 28, height: 28)
        if compact {
            icon
                .glassEffect(.regular, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        } else {
            icon
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder private var statusFace: some View {
        let label = (pictureStatus.map { Text(verbatim: $0) } ?? Text("View only")).font(.footnote.weight(.medium))
            .foregroundStyle(compact ? Color.primary : palette.muted)
            .multilineTextAlignment(.center)
            .lineLimit(pictureStatus == nil ? nil : 2)
            .padding(.horizontal, compact ? 10 : 0)
            .frame(minHeight: compact ? 26 : 44)
        if compact {
            label
                .glassEffect(.regular, in: Capsule())
                .frame(minHeight: pictureStatus == nil ? 44 : nil)
        } else {
            label
                .frame(minHeight: pictureStatus == nil ? 44 : nil)
        }
    }
}

/// The picture with its own controls; nothing below it takes room from chat.
private struct OCWatchCard: View {
    let entry: OCWatchRoster.Entry
    let name: String
    let watch: OCWatch
    let workspace: OCWorkspace
    let serverName: String
    let directory: String?
    let width: CGFloat
    let height: CGFloat
    let identity: OCWatchAttribution
    let switches: OCWatchSwitches?
    let visible: Bool
    let thumbnail: CGImage?
    let ownerOpened: Bool
    let tucked: Bool
    let ended: Bool
    let lastPicture: CGImage?
    let connectionFailure: String?
    let revealThrough: Date?
    let retryPreview: () -> Void
    let didCapture: (CGImage) -> Void
    let open: () -> Void
    let openPicker: () -> Void
    let hide: () -> Void
    let openChat: () -> Void
    let didPreview: (Bool) -> Void
    let didFail: (String) -> Void
    @State private var screen = OCWatchScreen()
    @State private var controlsShown = false
    @State private var controlsToken = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ocWatchAssistiveControls) private var assistiveControls
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @Environment(\.duetPalette) private var palette

    private static let controlsDuration: Duration = .seconds(3)

    private var use: OCWatchUse {
        entry.use ?? OCWatchUse(sessionID: entry.sessions.first ?? "", place: .serverChrome, changedAt: .distantPast)
    }
    private var pictured: Bool {
        entry.screen == nil ? thumbnail != nil : connecting && screen.broadcastReady
    }
    private var connecting: Bool { entry.broadcasting && !ended && workspace.isOnline }
    private var retainingPicture: Bool {
        (ended || !workspace.isOnline || !pictured) && (thumbnail != nil || lastPicture != nil)
    }
    private var pictureStatus: String? {
        guard retainingPicture else { return nil }
        if ended { return "Last picture · " + watch.subtitle(use, waiting: false, serverName: serverName) }
        return (connecting ? connectionFailure : nil) ?? String(localized: "Last picture")
    }
    private var waiting: Bool { !entry.attention.isEmpty }
    private var requests: [OCTakeoverAsk] { entry.requests(workspace.takeoverAsks) }
    private var pinsControls: Bool {
        assistiveControls ?? (voiceOverEnabled || switchControlEnabled)
    }
    private var controlsVisible: Bool { pinsControls || controlsShown || (!retainingPicture && liveFailure != nil) }
    private var liveFailure: String? {
        ownerOpened && !pictured && connecting ? connectionFailure : nil
    }
    private var takeOverRoute: (directory: String, controller: OCServerScreen)? {
        guard !ended, let directory, let access = entry.access, access != .viewOnly,
              let controller = access.controller else { return nil }
        return (directory, controller)
    }
    private var activeTakeOver: Bool {
        takeOverRoute != nil && workspace.isOnline && (entry.broadcasting || !requests.isEmpty)
    }

    var body: some View {
        let shown = visible && (pictured || (ownerOpened && (retainingPicture || connecting)))
        picture.dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .frame(width: width)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: OCWatchMotionGeometry.corner, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch.window")
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .accessibilityHidden(!shown)
        .onChange(of: shown, initial: true) { _, isShown in
            if !isShown { controlsShown = false }
            else if liveFailure != nil || revealThrough.map({ $0 > .now }) == true { keepControls() }
        }
        .task(id: ControlsTimer(shown: shown, active: controlsShown, token: controlsToken)) {
            guard shown, controlsShown,
                  (try? await Task.sleep(for: Self.controlsDuration)) != nil,
                  !Task.isCancelled else { return }
            if reduceMotion { controlsShown = false }
            else { withAnimation(.easeOut(duration: 0.18)) { controlsShown = false } }
        }
        .onChange(of: liveFailure, initial: true) { _, failure in
            guard shown, failure != nil else { return }
            keepControls()
        }
        .onChange(of: screen.broadcastReady, initial: true) { _, ready in
            if entry.screen != nil { didPreview(ready) }
        }
        .onChange(of: screen.broadcastIssue, initial: true) { _, issue in
            if let issue { didFail(issue) }
        }
    }

    private struct ControlsTimer: Equatable {
        let shown: Bool
        let active: Bool
        let token: Int
    }

    private func keepControls() {
        if reduceMotion {
            controlsShown = true
            controlsToken += 1
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { controlsShown = true }
            controlsToken += 1
        }
    }

    private var picture: some View {
        let shape = RoundedRectangle(cornerRadius: OCWatchMotionGeometry.corner, style: .continuous)
        return Button {
            keepControls()
        } label: {
            ZStack {
                palette.surface
                if entry.screen != nil {
                    OCWatchSharedPicture(entry: entry, workspace: workspace, directory: directory, compact: true, screen: $screen,
                                         tucked: tucked, didCapture: didCapture)
                } else if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().interpolation(.high).scaledToFit()
                }
                if ownerOpened, !pictured {
                    if retainingPicture, let lastPicture {
                        Image(decorative: lastPicture, scale: 1).resizable().interpolation(.high).scaledToFit()
                    } else if connecting, controlsVisible || connectionFailure == nil {
                        Text(verbatim: connectionFailure ?? "Connecting…")
                            .font(.footnote.weight(.medium))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.horizontal, 28)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, 52)
                            .accessibilityIdentifier("watch.reopening")
                    }
                }
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.screen == nil || ended
                            ? "\(name), \(watch.subtitle(use, waiting: waiting, serverName: serverName))" : name)
        .accessibilityValue([identity.spoken, pictureStatus].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Shows the picture controls; use Expand to open a larger view.")
        .modifier(OCWatchCorners(hide: hide))
        .accessibilityIdentifier("watch.open")
        .clipShape(shape)
        .overlay(alignment: .topLeading) { hideControl }
        .overlay(alignment: .topTrailing) { topControls }
        .overlay(alignment: .bottomLeading) { attentionControl }
        .overlay(alignment: .bottomTrailing) { retryControl }
        .overlay(alignment: .bottom) { bottomBar }
        .overlay(alignment: .top) { identityOverlay }
    }

    @ViewBuilder private var hideControl: some View {
        if controlsVisible {
            knob("xmark", "Hide window", id: "hide", run: hide)
                .transition(.opacity)
        }
    }

    @ViewBuilder private var topControls: some View {
        if controlsVisible {
            HStack(spacing: 0) {
                knob("arrow.up.left.and.arrow.down.right", "Expand", id: "expand") {
                    keepControls()
                    open()
                }
                .accessibilityHint("Opens a larger view")
                VStack(spacing: 0) {
                    if liveFailure == nil { stop }
                    if let switches, switches.count > 1 { screenCount(switches) }
                }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder private var attentionControl: some View {
        if let switches, !switches.attention.isEmpty {
            Button {
                keepControls()
                switches.openAttention()
            } label: {
                circle { OCWatchAttentionMark() }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(switches.attention.joined(separator: ", ") + " needs you")
            .accessibilityIdentifier("watch.attention")
            .padding(.bottom, controlsVisible && switches.canCycle ? 48 : 0)
        }
    }

    @ViewBuilder private var retryControl: some View {
        if controlsVisible, let failure = liveFailure {
            knob("arrow.clockwise", "Try again: \(failure)", id: "retry") {
                keepControls()
                retryPreview()
            }
            .padding(.bottom, (switches?.canCycle ?? false) ? 48 : 0)
            .transition(.opacity)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            if waiting, requests.isEmpty, entry.attention.count == 1 {
                answer
            }
            navigation
        }
    }

    private var navigation: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if controlsVisible, let switches, switches.canCycle {
                knob("chevron.left", "Previous session", id: "previous") {
                    keepControls()
                    switches.cycle(-1)
                }
            }
            Spacer(minLength: 0)
            compactAccess
            Spacer(minLength: 0)
            if controlsVisible, let switches, switches.canCycle {
                knob("chevron.right", "Next session", id: "next") {
                    keepControls()
                    switches.cycle(1)
                }
            }
        }
    }

    @ViewBuilder private var compactAccess: some View {
        VStack(spacing: 0) {
            if controlsVisible, let pictureStatus {
                OCWatchAccessRow(id: "watch.picture-status", compact: true, pictureStatus: pictureStatus)
            }
            if controlsVisible {
                screenAccess
            } else if activeTakeOver {
                activeTakeOverAccess
            }
        }
    }

    @ViewBuilder private var screenAccess: some View {
        if let access = entry.access {
            if access == .viewOnly, pictureStatus == nil {
                OCWatchAccessRow(id: "watch.viewOnly", compact: true)
            } else if let route = takeOverRoute {
                takeoverRow(route)
            }
        }
    }

    @ViewBuilder private var activeTakeOverAccess: some View {
        if activeTakeOver, let route = takeOverRoute {
            takeoverRow(route)
        }
    }

    private func takeoverRow(_ route: (directory: String, controller: OCServerScreen)) -> some View {
        OCWatchAccessRow(id: "watch.takeover", compact: true, available: workspace.isOnline, takeOver: {
            keepControls()
            watch.takeOver(route.controller, in: route.directory, ask: requests.count == 1 ? requests.first : nil)
        }, requests: requests, requestName: { watch.owners[$0.sessionID]?.sessionName ?? $0.title },
           chooseRequest: { ask in
            keepControls()
            watch.takeOver(route.controller, in: route.directory, ask: ask)
        })
    }

    @ViewBuilder private var identityOverlay: some View {
        let leading = 52.0, trailing = 100.0
        // The spoken identity remains on the card even where the glass tag
        // would be too narrow to show a name between the controls.
        if controlsShown, pictured, !ended, width >= leading + trailing + 56 {
            identityTag
                .padding(.top, 9)
                .padding(.leading, leading)
                .padding(.trailing, trailing)
                .transition(.opacity)
        }
    }

    private var identityTag: some View {
        HStack(spacing: 5) {
            Image(systemName: identity.symbol).fixedSize()
            Text(verbatim: identity.lead?.name ?? identity.source)
                .lineLimit(1).truncationMode(.tail).layoutPriority(1)
            if identity.extra > 0 { Text("+\(identity.extra)").monospacedDigit().fixedSize() }
            if let task = identity.lead?.task, identity.extra == 0 {
                Text(verbatim: "· " + task).lineLimit(1).truncationMode(.tail)
            }
        }
            .font(.footnote.weight(.semibold)).foregroundStyle(.primary)
            .padding(.horizontal, 10).frame(height: 30)
            .glassEffect(.regular, in: Capsule())
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Straight to the screen when that is what the conversation needs, or else to its question.
    private var answer: some View {
        Button {
            keepControls()
            if entry.screen != nil { openPicker() }
            else { openChat() }
        } label: {
            Text("Review").font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 15).frame(minHeight: 32)
                .glassEffect(.regular.interactive(), in: Capsule())
                .fixedSize()
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The larger target must not push the button up.
        .padding(.vertical, -6)
        .accessibilityIdentifier("watch.review")
    }

    @ViewBuilder private var stop: some View {
        if entry.sessions.count > 1 {
            let working = entry.sessions.compactMap { watch.log[$0] }.filter { !$0.isOver && $0.phase != .stopping }
            if !working.isEmpty {
                Menu {
                    ForEach(working) { member in
                        Button("Stop \(watch.owners[member.id]?.sessionName ?? watch.name(of: member))", role: .destructive) {
                            keepControls()
                            Task { await watch.stop(member) }
                        }
                    }
                } label: {
                    circle { Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.primary) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop a conversation")
                .accessibilityIdentifier("watch.stop")
            }
        } else if use.phase == .stopping {
            circle { ProgressView().controlSize(.mini).tint(palette.ink) }.accessibilityLabel("Stopping")
        } else if entry.use != nil, !use.isOver {
            knob("stop.fill", "Stop", id: "stop") {
                keepControls()
                Task { await watch.stop(use) }
            }
        }
    }

    private func screenCount(_ switches: OCWatchSwitches) -> some View {
        Button {
            keepControls()
            switches.choose()
        } label: {
            circle {
                Text("\(switches.count)").font(.footnote.weight(.bold)).monospacedDigit()
                    .foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.55)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(switches.count) screens open, showing \(switches.name)")
        .accessibilityHint("Opens the screen list")
        .accessibilityIdentifier("watch.choose")
    }

    private func knob(_ symbol: String, _ name: LocalizedStringKey, id: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            circle { Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(.primary) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityIdentifier("watch." + id)
    }

    private func circle<Face: View>(@ViewBuilder _ face: () -> Face) -> some View {
        face()
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: Circle())
            .padding(8)
            .frame(width: OCWatchPictureSize.controlTarget, height: OCWatchPictureSize.controlTarget)
            .contentShape(Rectangle())
    }
}

/// How the pictures are doing. The window makes no room for one while there is none.
struct OCWatchScreen {
    var mac = OCMacScreenPlayer.Link.opening
    var chromeLive = false
    var chromeFailed = false
    var decoded: OCWatchStillID?
    var failedStill: OCWatchStillID?

    var broadcastReady: Bool { (chromeLive && !chromeFailed) || mac == .live }

    var broadcastIssue: String? {
        if case .refused(let reason) = mac {
            return reason == OCScreenWire.needsPermission ? "Screen Recording isn’t allowed on this Mac."
                : "The Mac didn’t allow its screen to be watched."
        }
        if chromeFailed || mac == .lost { return "Couldn’t connect to the screen." }
        return nil
    }

    func floats(_ use: OCWatchUse, scope: UUID, waiting: Bool, hadPreview: Bool = false) -> Bool {
        waiting || use.hasWindowNotice || hasPreview(use, scope: scope, hadPreview: hadPreview)
    }

    func hasPreview(_ use: OCWatchUse, scope: UUID, hadPreview: Bool) -> Bool {
        if hasStill(use, scope: scope), !use.pictureIsOld || use.canPreparePreview || hadPreview { return true }
        guard use.canStream, hadPreview || use.canPreparePreview else { return false }
        switch use.place {
        case .serverChrome: return chromeLive && !chromeFailed
        case .mac: return showsMac(use)
        case .macChrome: return false
        }
    }

    func hasStill(_ use: OCWatchUse, scope: UUID) -> Bool {
        use.stillID(in: scope)?.isReady(decoded) == true
    }

    func showsStill(_ use: OCWatchUse, scope: UUID) -> Bool {
        hasStill(use, scope: scope) && (use.isOver || (use.place == .serverChrome ? !chromeLive : !showsMac(use)))
    }

    func showsMac(_ use: OCWatchUse) -> Bool { use.macLiveEligible && mac == .live }

    func shows(_ use: OCWatchUse, scope: UUID, compact: Bool = false) -> Bool {
        if hasStill(use, scope: scope) { return true }
        guard !use.isOver else { return false }
        return switch use.place {
        case .serverChrome: (!compact || use.chromeLiveEligible) && !chromeFailed
        case .mac: showsMac(use)
        case .macChrome: false
        }
    }
}

/// Only a screenshot that the conversation's tool returned.
private struct OCWatchView: View {
    let use: OCWatchUse
    let workspace: OCWorkspace
    let compact: Bool
    @Binding var screen: OCWatchScreen
    @Environment(\.duetPalette) private var palette
    private var scope: UUID { workspace.api.scopeID }

    var body: some View {
        ZStack {
            palette.subtle
            if let picture = use.picture, let identity = use.stillID(in: scope) {
                OCWatchImage(picture: picture, identity: identity, client: workspace.client, pixels: compact ? 960 : 2_400) { image in
                    guard workspace.watch.log[use.id]?.stillID(in: workspace.api.scopeID) == identity else { return }
                    screen.decoded = image != nil ? identity : nil
                    screen.failedStill = image == nil ? identity : nil
                }
                .id(identity)
                .accessibilityHidden(!screen.showsStill(use, scope: scope))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Neither the caller's activity nor its saved screenshot can change which broadcast this reads.
private struct OCWatchSharedPicture: View {
    let entry: OCWatchRoster.Entry
    let workspace: OCWorkspace
    let directory: String?
    let compact: Bool
    @Binding var screen: OCWatchScreen
    var tucked = false
    var didCapture: ((CGImage) -> Void)? = nil

    var body: some View {
        if entry.broadcasting, workspace.isOnline, let directory, let source = entry.screen {
            switch source {
            case .chrome, .desktop:
                if !screen.chromeFailed {
                    OCServerChromeWatch(api: workspace.api, directory: directory,
                                        screen: source == .chrome ? .chrome : .desktop, live: $screen.chromeLive,
                                        requiresPicture: true, tucked: tucked, didCapture: didCapture) {
                        screen.chromeFailed = true
                    }
                    .accessibilityLabel(source.name)
                }
            case .studio, .mac:
                if let use = entry.use, case .mac(let name) = use.place {
                    OCMacScreenWatch(api: workspace.api, directory: directory, mac: name, pixels: compact ? 960 : 1_920,
                                     until: use.leavesAt, works: {
                        let active = workspace.watch.log.uses.filter { OCWatchSharedScreen($0.place) == source && !$0.isOver }
                        return try await workspace.watch.stillWorks(active.map(\.id))
                    }, link: $screen.mac, onSnapshot: didCapture)
                }
            }
        }
    }
}

/// Prepare just the next requested broadcast. Only a real pixel snapshot can
/// replace the visible card; a connection or a placeholder is not a picture.
private struct OCWatchCycleLoader: View {
    let entry: OCWatchRoster.Entry
    let workspace: OCWorkspace
    let directory: String?
    let didCapture: (CGImage) -> Void
    let didFail: (String) -> Void
    @State private var screen = OCWatchScreen()

    var body: some View {
        OCWatchSharedPicture(entry: entry, workspace: workspace, directory: directory, compact: true,
                             screen: $screen, tucked: true, didCapture: didCapture)
            .onChange(of: screen.broadcastIssue) { _, issue in
                if let issue { didFail(issue) }
            }
    }
}

struct OCWatchSharedDetail: View {
    let entry: OCWatchRoster.Entry
    let workspace: OCWorkspace
    let directory: String?
    let members: [OCWatchMember]
    let openChat: (String) -> Void
    var knownIssue: String?
    var ended = false
    var didPreview: () -> Void = {}
    @State private var screen = OCWatchScreen()
    @State private var retry = 0
    @Environment(\.duetPalette) private var palette

    private var requests: [OCTakeoverAsk] {
        entry.requests(workspace.takeoverAsks)
    }

    var body: some View {
        let identity = workspace.watch.attribution(for: entry)
        VStack(spacing: 10) {
            HStack {
                OCWatchIdentityHeader(identity: identity, openChat: openChat)
                Spacer()
                Button { workspace.watch.opened = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .ocCancelKey { workspace.watch.opened = nil }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("watch.close")
            }
            ScrollView {
                OCWatchSharedPicture(entry: entry, workspace: workspace, directory: directory, compact: false, screen: $screen)
                    .id(retry)
                    .aspectRatio(1.6, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                if ended {
                    Text("This screen session ended.").font(.footnote).foregroundStyle(palette.muted)
                } else if !screen.broadcastReady, let issue = screen.broadcastIssue ?? (retry == 0 ? knownIssue : nil) {
                    Text(verbatim: issue).font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityIdentifier("watch.issue")
                    Button("Try again") { screen = OCWatchScreen(); retry += 1 }
                        .frame(minHeight: 44)
                } else if !screen.broadcastReady {
                    Text("Waiting for a picture…").font(.footnote).foregroundStyle(palette.muted)
                }
                ForEach(members.filter { $0.id != identity.lead?.id }) { member in
                    OCWatchMemberButton(member: member, openChat: openChat,
                                        alsoUsed: identity.recent.contains { $0.id == member.id })
                }
            }
            .frame(minHeight: 0)
            if entry.access == .viewOnly {
                OCWatchAccessRow(id: "watch.viewOnly")
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            } else if !ended, let directory, let controller = entry.access?.controller {
                OCWatchAccessRow(id: "watch.takeover", available: workspace.isOnline, takeOver: {
                    workspace.watch.takeOver(controller, in: directory, ask: requests.count == 1 ? requests.first : nil)
                }, requests: requests, requestName: { workspace.watch.owners[$0.sessionID]?.sessionName ?? $0.title },
                   chooseRequest: { ask in
                    workspace.watch.takeOver(controller, in: directory, ask: ask)
                })
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            }
        }
        .padding(16)
        .foregroundStyle(palette.ink)
        .background(palette.background)
        #if os(macOS)
        .frame(idealWidth: 620, idealHeight: 620)
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch.detail")
        .onChange(of: screen.broadcastReady) { _, ready in if ready { didPreview() } }
    }
}

/// What happens, in words, while there is no picture.
private struct OCWatchSummary: View {
    let use: OCWatchUse
    /// The larger view lists the steps already.
    let step: Bool
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let page = use.page {
                HStack(spacing: 8) {
                    Image(systemName: "globe").frame(width: 18).accessibilityHidden(true)
                    Text(verbatim: page.site).lineLimit(1)
                }
                .font(.footnote).foregroundStyle(palette.muted)
                if let title = page.title {
                    Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(2)
                }
            }
            if step, let last = use.compactStep {
                HStack(spacing: 8) {
                    Image(systemName: last.words.symbol).foregroundStyle(last.running ? palette.info : palette.muted)
                        .frame(width: 18).accessibilityHidden(true)
                    Text(verbatim: last.text).foregroundStyle(palette.ink).lineLimit(2)
                }
                .font(.subheadline.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An attachment is not visible or captioned until its own pixels finish decoding.
private struct OCWatchImage: View {
    let picture: OCWatchPicture
    let identity: OCWatchStillID
    let client: OCSessionClient
    let pixels: Int
    let ready: (CGImage?) -> Void
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityLabel("Screenshot")
        .task(id: identity) { [picture, client, pixels] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let data = try? await client.attachmentData(picture.file),
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels
                ] as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            image = decoded
            ready(decoded)
        }
    }
}

/// Watches the server's Chrome or desktop without being able to touch it.
struct OCServerChromeWatch: View {
    let api: OCAPI
    let directory: String
    let screen: OCServerScreen
    let showProgress: Bool
    let requiresPicture: Bool
    let tucked: Bool
    let didCapture: ((CGImage) -> Void)?
    let failed: () -> Void
    @Binding private var live: Bool
    @State private var display: OCServerChromeDisplay
    @State private var page: URL?
    @State private var opening = 0
    @State private var failures = 0
    @Environment(\.scenePhase) private var scenePhase

    init(api: OCAPI, directory: String, screen: OCServerScreen = .chrome,
         live: Binding<Bool> = .constant(false), showProgress: Bool = true,
         requiresPicture: Bool = false, tucked: Bool = false, didCapture: ((CGImage) -> Void)? = nil,
         failed: @escaping () -> Void) {
        self.api = api
        self.directory = directory
        self.screen = screen
        self.showProgress = showProgress
        self.requiresPicture = requiresPicture
        self.tucked = tucked
        self.didCapture = didCapture
        self.failed = failed
        _live = live
        _display = State(initialValue: OCServerChromeDisplay(control: false, screen: screen, watchPicture: requiresPicture,
                                                            onSnapshot: didCapture))
    }

    private var pictured: Bool { display.link == .live && (!requiresPicture || display.picture == .ready) }

    private struct Attempt: Equatable {
        let number: Int
        let active: Bool
    }

    var body: some View {
        ZStack {
            if let page {
                OCServerChromeSurface(display: display, page: page).id(opening)
                    .task(id: display.link) { await display.timeOutOpening() }
                    .opacity(pictured ? 1 : 0)
            }
            if showProgress, !pictured { ProgressView() }
        }
        .task(id: Attempt(number: opening, active: scenePhase == .active)) {
            guard scenePhase == .active, page == nil || display.link != .live else { return }
            // Reconnect immediately after the first loss; back off only when
            // the replacement also fails, so a tap doesn't inherit a fixed wait.
            if requiresPicture, failures > 1,
               (try? await Task.sleep(for: .seconds(failures - 1))) == nil { return }
            do {
                let client = OCServerChromeClient(api: api, directory: directory)
                let token = screen == .chrome ? try await client.watch() : try await client.desktop()
                guard !Task.isCancelled else { return }
                guard let address = OCServerChromeClient.page(on: api.baseURL, token: token, control: false, screen: screen) else { return failed() }
                page = address
            } catch {
                guard !Task.isCancelled else { return }
                if requiresPicture { retryConnection() }
                else { failed() }
            }
        }
        .onChange(of: pictured, initial: true) { _, pictured in
            live = pictured
            if pictured { failures = 0 }
        }
        .task(id: tucked && pictured) {
            guard tucked, pictured, let didCapture else { return }
            for delay in [Duration.zero, .milliseconds(30), .milliseconds(120), .milliseconds(250)] {
                guard (try? await Task.sleep(for: delay)) != nil else { return }
                if let snapshot = await display.captureSnapshot() { didCapture(snapshot); return }
            }
        }
        .onChange(of: display.picture) { _, picture in
            if picture == .unavailable, page != nil { retryConnection() }
        }
        .onChange(of: display.link) { _, link in
            if link == .lost, page != nil { retryConnection() }
        }
        .onDisappear { live = false }
    }

    private func retryConnection() {
        // A failed ticket is part of the same bounded reconnect, not a reason to
        // dismantle the player after just one temporary failure.
        failures += 1
        guard failures <= 3 else { return failed() }
        page = nil
        opening += 1
    }
}

/// The larger view, with what happened so far.
struct OCWatchDetail: View {
    let sessionID: String
    let watch: OCWatch
    let workspace: OCWorkspace
    let serverName: String
    let directory: String?
    let openChat: (OCWatchUse) -> Void
    var knownIssue: String?
    var openConversation: ((String) -> Void)?
    var fallbackUse: OCWatchUse? = nil
    @State private var screen = OCWatchScreen()
    @Environment(\.duetPalette) private var palette

    private var shownUse: OCWatchUse? { watch.log[sessionID] ?? fallbackUse }
    private var pictured: Bool {
        shownUse.map { screen.hasStill($0, scope: workspace.api.scopeID) } ?? false
    }

    var body: some View {
        Group {
            if let use = shownUse {
                content(use)
            } else {
                // The conversation was deleted while this was open.
                Color.clear.onAppear { watch.opened = nil }
            }
        }
        .background(palette.background)
        #if os(iOS)
        .presentationDetents(pictured ? [.large] : [.medium, .large])
        #else
        .frame(idealWidth: 620, idealHeight: pictured ? 680 : 420)
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch.detail")
    }

    private func content(_ use: OCWatchUse) -> some View {
        let waiting = watch.waits(use, in: workspace)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                OCWatchIdentityHeader(
                    identity: watch.attribution(for: .init(id: OCWatchRoster.chatID(use.id), screen: nil, use: use)),
                    openChat: { id in if let openConversation { openConversation(id) } else { openChat(use) } }
                )
                .frame(maxWidth: .infinity)
                Button { watch.opened = nil } label: {
                    Image(systemName: "xmark").ocIconSize().foregroundStyle(palette.ink)
                        .frame(width: 44, height: 44).background(palette.surface, in: Circle())
                        .overlay(Circle().strokeBorder(palette.border, lineWidth: 1)).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .ocCancelKey { watch.opened = nil }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("watch.close")
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    OCWatchView(use: use, workspace: workspace, compact: false, screen: $screen)
                        // Without a picture, it stays to connect, and takes no room.
                        .aspectRatio(pictured ? 1.6 : 400, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                        .padding(.horizontal, 16)
                        .opacity(pictured ? 1 : 0)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: watch.subtitle(use, waiting: waiting, serverName: serverName))
                            .font(.subheadline).foregroundStyle(waiting ? palette.warn : palette.muted)
                        if !pictured, use.page != nil { OCWatchSummary(use: use, step: false).padding(.leading, 2) }
                        if !workspace.isOnline {
                            Text("The server is offline.")
                                .font(.footnote).foregroundStyle(palette.muted).padding(.leading, 2)
                                .accessibilityIdentifier("watch.issue")
                        }
                        TimelineView(.periodic(from: .now, by: 1)) { time in
                            VStack(alignment: .leading, spacing: 12) {
                                if let caption = caption(use, now: time.date) {
                                    Text(verbatim: caption).font(.subheadline).foregroundStyle(palette.muted).padding(.leading, 2)
                                }
                                steps(use, now: time.date)
                            }
                        }
                        if let issue = use.issue {
                            Text(verbatim: issue).font(.footnote).foregroundStyle(palette.warn).padding(.leading, 2)
                        }
                        if workspace.isOnline, !pictured, let issue = knownIssue, issue != use.issue {
                            Text(verbatim: issue).font(.footnote).foregroundStyle(palette.muted).padding(.leading, 2)
                                .accessibilityIdentifier("watch.issue")
                        }
                    }
                    .padding(16)
                    actions(use, waiting: waiting)
                }
            }
            .frame(minHeight: 0)
            if let directory, use.place == .serverChrome, !use.isOver {
                let requests = workspace.takeoverAsks.filter { $0.screen == .chrome && $0.belongs(to: use.id) }
                OCWatchAccessRow(id: "watch.larger.takeover", available: workspace.isOnline, takeOver: {
                    watch.takeOver(.chrome, in: directory, ask: requests.count == 1 ? requests.first : nil)
                }, requests: requests, requestName: { watch.owners[$0.sessionID]?.sessionName ?? $0.title },
                   chooseRequest: { ask in
                    watch.takeOver(.chrome, in: directory, ask: ask)
                })
                .padding(.horizontal, 16).padding(.vertical, 8)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            } else if use.place != .serverChrome {
                OCWatchAccessRow(id: "watch.viewOnly")
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
        }
    }

    private func caption(_ use: OCWatchUse, now: Date) -> String? {
        let still = screen.showsStill(use, scope: workspace.api.scopeID)
            ? use.picture.map { "Screenshot from " + Self.age($0.at, now: now, short: false) } : nil
        if use.isOver { return still }
        return still ?? (use.page == nil ? "No picture of the screen yet" : nil)
    }

    private func steps(_ use: OCWatchUse, now: Date) -> some View {
        let recent = Array(use.steps.suffix(12).reversed())
        return VStack(spacing: 0) {
            ForEach(recent) { step in
                if step.id != recent.first?.id { Divider().overlay(palette.border).padding(.leading, 47) }
                HStack(spacing: 12) {
                    Image(systemName: step.words.symbol).foregroundStyle(step.running ? palette.info : palette.faint)
                        .frame(width: 20).accessibilityHidden(true)
                    Text(verbatim: step.text).font(.callout.weight(step.running ? .medium : .regular)).foregroundStyle(palette.ink)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: step.running ? "Now" : Self.age(step.at, now: now, short: true))
                        .font(.subheadline).foregroundStyle(palette.muted).monospacedDigit()
                }
                .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 46)
                .accessibilityElement(children: .combine)
            }
        }
        .duetCard(cornerRadius: 18)
    }

    private static func age(_ date: Date, now: Date, short: Bool) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if short { return seconds < 60 ? "\(seconds) sec" : "\(seconds / 60) min" }
        switch seconds {
        case 0: return "just now"
        case 1: return "1 second ago"
        case 2..<60: return "\(seconds) seconds ago"
        case 60..<120: return "1 minute ago"
        case 120..<7_200: return "\(seconds / 60) minutes ago"
        default: return "\(seconds / 3_600) hours ago"
        }
    }

    @ViewBuilder private func actions(_ use: OCWatchUse, waiting: Bool) -> some View {
        let ask = watch.ask(of: use, in: workspace)
        let server = !use.isOver && directory != nil && use.place == .serverChrome
        let question = waiting && ask == nil
        VStack(spacing: 4) {
            if server || use.isOver {
                Button(question ? "Review in chat" : "Open chat") { openChat(use) }
                    .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                    .accessibilityIdentifier("watch.chat")
            }
            if !use.isOver {
                HStack(spacing: 10) {
                    if !server {
                        wide(question ? "Review in chat" : "Open chat", id: "chat") { openChat(use) }
                    }
                    wide("Stop", symbol: "stop.fill", prominent: !server, id: "stop") { Task { await watch.stop(use) } }
                        .disabled(use.phase == .stopping)
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
    }

    private func wide(_ title: LocalizedStringKey, symbol: String? = nil, prominent: Bool = false, id: String,
                      run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 9) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14)) }
                Text(title)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(prominent ? palette.primaryButtonForeground : palette.ink)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(prominent ? palette.primaryButtonBackground : palette.surface, in: Capsule())
            .overlay { if !prominent { Capsule().strokeBorder(palette.border, lineWidth: 1) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("watch.larger." + id)
    }
}
