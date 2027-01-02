import Foundation

/// A tapped visitor-comment alert. The push ID is only a key: the paired server says what it was about.
struct OCVisitorAlert: Equatable, Sendable {
    let namespace: OCVisitorScope.Namespace
    let pushID: String
    let sessionID: String

    init?(_ message: OCPushMessage) {
        guard let pushID = message.id, !pushID.isEmpty, let sessionID = message.sessionID, !sessionID.isEmpty,
              let namespace = [OCVisitorScope.Namespace.publicLinks, .namedLinks]
                  .first(where: { message.data["kind"].string == $0.rawValue + ".visitor.v1" }) else { return nil }
        (self.namespace, self.pushID, self.sessionID) = (namespace, pushID, sessionID)
    }
}

/// The comment a tapped alert opens. It is kept in memory only.
struct OCVisitorFocus: Equatable, Sendable {
    let id: String
    let scope: OCVisitorScope
    /// nil when the server couldn't read it again.
    let comment: OCVisitorComment?
}

struct OCVisitorNotice: Equatable, Sendable {
    let title: String
    let message: String?

    static var unverified: Self {
        .init(title: String(localized: "Couldn’t open this comment"),
              message: String(localized: "OpenCode couldn’t verify its main chat."))
    }

    /// The main chat is open, but nothing says which comment the tap was about.
    static var unloaded: Self {
        .init(title: String(localized: "Couldn’t open this comment"),
              message: String(localized: "OpenCode couldn’t load it."))
    }

    static func gone(_ comment: OCVisitorComment?) -> Self {
        .init(title: String(localized: "This artifact is no longer available"), message: words(comment))
    }

    static func unreachable(_ comment: OCVisitorComment?) -> Self {
        .init(title: String(localized: "This artifact couldn’t be loaded"), message: words(comment))
    }

    private static func words(_ comment: OCVisitorComment?) -> String? {
        comment.map {
            // An invited visitor is named by their address, as in the comment list.
            let handle = $0.author == $0.verifiedEmail ? $0.author.split(separator: "@").first.map(String.init) : nil
            return (handle ?? $0.author) + ": " + $0.text
        }
    }
}

struct OCVisitorAlertDestination: Sendable {
    enum Content: Sendable {
        case artifact(OCArtifactItem)
        case comment(OCArtifactItem, OCVisitorFocus)
        case notice(OCVisitorNotice)
    }
    let chat: OCSession
    let content: Content
    /// The publication record already read and checked for this tap.
    let publication: OCValue?
}

/// Gives up on what is still unanswered after `limit`, so a tap never seems dead.
@MainActor private func answered<Value: Sendable>(
    within limit: Duration, _ read: @escaping @MainActor @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await read() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}

extension OCWorkspace {
    /// Asks what a tapped alert was about and proves its main chat. nil when the alert's chat can't be
    /// proven to be an open main chat, and an error when the server couldn't be reached to prove it.
    /// Nothing is drafted or sent.
    func visitorAlertDestination(_ alert: OCVisitorAlert,
                                 patience: Duration) async throws -> OCVisitorAlertDestination? {
        let epoch = connectionEpoch
        func checkVisit() throws {
            try Task.checkCancellation()
            guard !deactivated, isOnline, epoch == connectionEpoch else { throw CancellationError() }
        }
        func mainChat(of author: String) async throws -> OCSession {
            try await verifiedVisitorMain(alert.sessionID, authors: [author], checkVisit: checkVisit)
        }
        func fallback() async throws -> OCVisitorAlertDestination? {
            try checkVisit()
            // The lookup failed or took too long. The alert's own chat still opens if it is an open main chat.
            do {
                let own = try await answered(within: patience / 2) { try await mainChat(of: alert.sessionID) }
                return .init(chat: own, content: .notice(.unloaded), publication: nil)
            } catch {
                try checkVisit()
                if let refused = error as? OCError, (refused.status ?? 400) < 500 { return nil }
                throw error
            }
        }
        let failed = OCError("OpenCode couldn’t load this comment.")
        let deadline = ContinuousClock.now.advanced(by: patience)
        func remaining() -> Duration {
            let now = ContinuousClock.now
            return now < deadline ? deadline - now : .zero
        }
        struct Lookup: Sendable {
            let answer: OCValue
            let scope: OCVisitorScope
            let author: String
            let sessions: [String: OCSession]
            let places: [String: OCValue]
        }
        let lookup: Lookup
        do {
            lookup = try await answered(within: remaining()) {
                try checkVisit()
                let current = try await self.client.session(alert.sessionID)
                try checkVisit()
                guard let directory = current.directory, !directory.isEmpty else { throw failed }
                let api = self.api
                async let placeRead = readVisitorPlace(api, directory: directory)
                async let answerRead = readVisitorAnswer(api, alert: alert, directory: directory)
                let (place, resolved) = try await (placeRead, answerRead)
                try checkVisit()
                guard resolved["pushID"].string?.utf8.elementsEqual(alert.pushID.utf8) == true,
                      resolved["sessionID"].string?.utf8.elementsEqual(alert.sessionID.utf8) == true,
                      let artifactID = resolved["artifactID"].string, !artifactID.isEmpty,
                      let folder = resolved["directory"].string, !folder.isEmpty,
                      let author = resolved["sourceSessionID"].string else { throw failed }
                return Lookup(answer: resolved,
                              scope: OCVisitorScope(artifactID: artifactID, directory: folder, namespace: alert.namespace),
                              author: author, sessions: [alert.sessionID: current], places: [directory: place])
            }
        } catch {
            if let result = try await fallback() { return result }
            return nil
        }
        let scope = lookup.scope, answer = lookup.answer
        // The page record can download while the main chat is still being verified.
        let publicationTask = Task {
            let record = try await OCArtifactLibrary(api: self.api).publishedContent(scope.artifactID)
            return record
        }
        let chat: OCSession
        do {
            try checkVisit()
            chat = try await answered(within: remaining()) {
                try checkVisit()
                return try await self.verifiedVisitorMain(alert.sessionID, authors: [lookup.author], checkVisit: checkVisit,
                                                          prefetchedSessions: lookup.sessions, prefetchedLocations: lookup.places)
            }
        } catch {
            publicationTask.cancel()
            if let result = try await fallback() { return result }
            return nil
        }
        let claimsDeleted = answer["commentDeleted"].bool == true
        let comment = claimsDeleted ? nil : try? OCVisitorCommentsAPI(api: api, scope: scope).decodeComment(answer["comment"])
        let record: OCValue
        do {
            record = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: OCValue.self) { group in
                    group.addTask { try await publicationTask.value }
                    group.addTask {
                        try await Task.sleep(for: patience)
                        publicationTask.cancel()
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    guard let value = try await group.next() else { throw CancellationError() }
                    return value
                }
            } onCancel: {
                publicationTask.cancel()
            }
        } catch {
            publicationTask.cancel()
            try checkVisit()
            // Only the server saying so means the artifact is gone.
            let gone = (error as? OCError)?.artifactMissing == true
            return .init(chat: chat, content: .notice(gone ? .gone(comment) : .unreachable(comment)), publication: nil)
        }
        try checkVisit()
        let info = record["data"]["info"]
        guard record["location"]["workspaceID"] == .null, OCArtifactItem.publicationID(info) == scope.artifactID,
              info["provider"] == "local", info["visibility"] == "local",
              let artifact = OCArtifactItem(published: info, workspace: nil) else {
            return .init(chat: chat, content: .notice(.unreachable(comment)), publication: nil)
        }
        if claimsDeleted, answer["comment"] == .null, answer["problem"] == .null,
           record["location"]["directory"].string?.utf8.elementsEqual(scope.directory.utf8) == true {
            return .init(chat: chat, content: .artifact(artifact), publication: record)
        }
        return .init(chat: chat, content: .comment(artifact, .init(id: alert.pushID, scope: scope, comment: comment)),
                     publication: record)
    }
}

extension OpenCodeApplication {
    /// Opens the comment a tapped alert was about, inside its main chat. False keeps the tap for another try.
    func openVisitorAlert(_ alert: OCVisitorAlert, in workspace: OCWorkspace, sceneID: UUID? = nil,
                          patience: Duration = .seconds(8)) async -> Bool {
        let initialRoom = sceneID.flatMap { windowRoom(in: $0) }
        guard self.workspace === workspace, workspace.isOnline, sceneID == nil || initialRoom != nil,
              let presentation = windowPresentation(in: initialRoom) else { return false }
        cancelArtifactReturn()
        let navigation = workspace.navigationGeneration, shown = workspace.activeID
        let found: OCVisitorAlertDestination?
        do {
            found = try await workspace.visitorAlertDestination(alert, patience: patience)
        } catch is CancellationError { return false }
        catch {
            if self.workspace === workspace { workspace.error = OCServerSelection.explain(error) }
            return false
        }
        guard !Task.isCancelled, self.workspace === workspace, sheet == nil, !learnSheetOpen else { return false }
        // A chat the owner chose while this loaded is newer than the tap.
        if shown != nil, let navigation, workspace.navigationGeneration != navigation { return true }
        let room = sceneID.flatMap { windowRoom(in: $0) }
        guard (sceneID == nil || room != nil), windowPresentation(in: room) === presentation else { return false }
        guard let found else {
            showVisitorNotice(.unverified, room: room)
            return true
        }
        workspace.openVerified(found.chat)
        guard !Task.isCancelled, self.workspace === workspace, workspace.activeID == found.chat.id else { return false }
        if case .notice(let notice) = found.content {
            // The native notice doesn't need to dismiss a reader or any work it holds.
            if presentation.artifact == nil {
                keepReaderChat(nil, in: room)
                uncoverChat(in: room)
                tab = .chat
            }
            showVisitorNotice(notice, room: room)
            return true
        }
        uncoverChat(in: room)
        widgetChatRequest = .init(focus: nil, sceneID: sceneID)
        tab = .chat
        // The notification tap was counted on receipt, not when its artifact arrives.
        switch found.content {
        case .notice:
            break
        case .artifact(let artifact):
            let kept = keptVisitorArtifact(artifact, in: workspace, room: room)
            open(.artifact(kept), publication: found.publication, room: room, from: workspace.thread, choosing: false)
        case .comment(let artifact, let focus):
            let kept = keptVisitorArtifact(artifact, in: workspace, room: room)
            open(.artifact(kept), publication: found.publication, room: room, from: workspace.thread, choosing: false)
            guard let current = presentation.artifact, current.item == .artifact(kept) else { return true }
            current.visitorFocus = focus
            current.visitorScope = focus.scope
        }
        return true
    }

    private func keptVisitorArtifact(_ incoming: OCArtifactItem, in workspace: OCWorkspace,
                                     room: OCWindowRoom?) -> OCArtifactItem {
        guard let current = windowPresentation(in: room)?.artifact,
              case .artifact(let existing) = current.item, existing.id == incoming.id,
              current.originID == workspace.activeID,
              existing.changingReview == nil, existing.reviewFromQuestion == nil, existing.openingQuestion == nil,
              existing.presentingChat == nil || existing.presentingChat == workspace.activeID,
              workspace.showsArtifactDelivery(existing.delivery) else { return incoming }
        return existing
    }
}

private func readVisitorPlace(_ api: OCAPI, directory: String) async throws -> OCValue {
    let place = try await api.get("/api/location", query: OCAPI.location(directory))
    return place
}

private func readVisitorAnswer(_ api: OCAPI, alert: OCVisitorAlert, directory: String) async throws -> OCValue {
    let answer = try await api.send("POST", "/api/rpc/\(alert.namespace.rawValue)/resolveVisitorAlert",
        body: ["input": ["pushID": .string(alert.pushID), "sessionID": .string(alert.sessionID)]],
        query: OCAPI.location(directory))
    return answer["output"]
}
