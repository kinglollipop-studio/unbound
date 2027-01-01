import Foundation

/// Only the Artifacts plugin's explicit, archived review requests become decisions. The title, HTML and a
/// conversation that merely mentions the artifact aren't evidence that the owner was asked to approve it.
enum OCMockupReview {
    enum Status: String, Sendable { case pending, approved, changes }

    /// An authoritative refusal before native admission, not a lost receipt.
    struct NotAdmitted: LocalizedError {
        var errorDescription: String? { String(localized: "This review changed before your decision could be sent. Open the current version to try again.") }
    }

    /// The Artifacts plugin hands the model this exact, versioned native question. The native
    /// question remains the waiting item; its app action takes the owner to the mockup to decide.
    struct Question {
        struct Opening: Codable, Hashable, Sendable {
            let author: String
            let description: String

            func target(in reviews: Index, at location: Location) -> Target? {
                guard location.session == author, let active = reviews.current(updated: location.updated),
                      active.question == description, active.status == .pending else { return nil }
                return location.target(active)
            }
        }
        let words: String
        let url: URL
        let artifact: String
        let description: String
        let message: String?

        init?(_ form: OCValue) {
            guard OCSessionClient.isAgentQuestion(form), form["title"].string == "Questions",
                  form["fields"].array.count == 1, let field = form["fields"].array.first,
                  field["key"].string == "q0", field["title"].string == "Mockup review",
                  field["type"].string == "string", let text = field["description"].string,
                  let link = OCArtifactViewLink.mockupReviewReader(in: text) else { return nil }
            (words, url, artifact) = (link.words, link.url, link.artifact)
            description = text
            message = form["metadata"]["tool"]["messageID"].string
        }

        func delivery(in author: String) -> OCArtifactItem.Delivery? {
            message.map { .init(session: author, message: $0) }
        }

        func openingItem(author: String) -> OCArtifactItem {
            let item = OCArtifactItem(publication: artifact, linkTitle: String(localized: "Open mockup"))
                .openingReview(.init(author: author, description: description))
            return message.map { item.delivered(in: author, by: $0) } ?? item
        }

    }

    struct Option: Identifiable, Hashable, Sendable {
        let label: String
        let path: String
        var id: String { label }
    }

    struct Version: Identifiable, Equatable, Sendable {
        let number: Int
        let updated: Int
        let title: String
        let entry: String
        let session: String
        let status: Status
        let options: [Option]
        let choice: String?
        let decisionID: String?
        let question: String?

        var id: Int { number }

        init?(_ raw: OCValue) {
            guard let number = raw["revision"].int, number > 0,
                  let updated = raw["serverUpdatedTime"].int,
                  let title = raw["title"].string,
                  let entry = raw["entry"].string, OCArtifactPath.components(entry) != nil,
                  let session = raw["sessionID"].string, session.hasPrefix("ses_"),
                  let status = Status(rawValue: raw["status"].string ?? "") else { return nil }
            let rows = raw["options"].array
            let options = rows.compactMap { row -> Option? in
                guard let label = row["label"].string, !label.isEmpty,
                      let path = row["path"].string, OCArtifactPath.components(path) != nil else { return nil }
                return .init(label: label, path: path)
            }
            let choice = raw["choice"].string
            let decision = raw["decisionID"].string
            guard options.count == rows.count, Set(options.map(\.id)).count == options.count,
                  choice == nil || options.contains(where: { $0.label == choice }),
                  status == .pending || decision?.hasPrefix("msg_") == true else { return nil }
            (self.number, self.updated, self.title, self.entry, self.session) = (number, updated, title, entry, session)
            (self.status, self.options, self.choice, decisionID) = (status, options, choice, decision)
            question = raw["question"].string
        }

        var label: String {
            switch status {
            case .pending: String(localized: "Needs you · Version \(number)")
            case .approved:
                if let choice { String(localized: "Approved · v\(number) · \(choice)") }
                else { String(localized: "Approved · v\(number)") }
            case .changes: String(localized: "Changes requested · v\(number)")
            }
        }

        func canApprove(choice: String?, path: String?) -> Bool {
            guard status != .changes, let path else { return false }
            if options.isEmpty { return choice == nil && path == entry }
            return options.contains { $0.label == choice && $0.path == path }
        }
    }

    struct Location: Equatable, Hashable, Sendable {
        let artifact: String
        let directory: String
        let session: String
        let updated: Int

        init?(_ content: OCValue, artifact: String) {
            let info = content["data"]["info"]
            guard info["id"].string == artifact, info["provider"].string == "local",
                  let entry = info["entry"].string,
                  ["html", "htm"].contains((entry as NSString).pathExtension.lowercased()),
                  let directory = content["location"]["directory"].string,
                  directory.hasPrefix("/"), let session = info["sessionID"].string, session.hasPrefix("ses_"),
                  let updated = info["time"]["updated"].int else { return nil }
            (self.artifact, self.directory, self.session, self.updated) = (artifact, directory, session, updated)
        }

        func target(_ version: Version) -> Target {
            .init(artifact: artifact, directory: directory, version: version.number, updated: version.updated,
                  decisionID: version.decisionID)
        }
    }

    /// The exact context of a send can outlive the displayed version, including after closing the app.
    struct Target: Codable, Hashable, Sendable {
        let artifact: String
        let directory: String
        let version: Int
        let updated: Int
        let decisionID: String?

        func isDifferentVersion(than other: Self?) -> Bool {
            artifact != other?.artifact || version != other?.version || updated != other?.updated
        }
    }

    struct Approval: Codable, Equatable, Sendable {
        let id: UUID
        let target: Target
        let session: String
        let choice: String?

        init(target: Target, session: String, choice: String?) {
            id = UUID()
            self.target = target
            self.session = session
            self.choice = choice
        }
    }

    struct Index: Equatable, Sendable {
        let versions: [Version]
        let latest: Int?

        init(_ output: OCValue = .null, session: String? = nil) {
            let rows = output["revisions"].array.compactMap(Version.init).filter { $0.session == session }
            let counts = Dictionary(grouping: rows, by: \.number)
            versions = rows.filter { counts[$0.number]?.count == 1 }.sorted { $0.number < $1.number }
            latest = output["latestRevision"].int
        }

        func current(updated: Int?) -> Version? {
            guard let updated, let latest else { return nil }
            return versions.first { $0.number == latest && $0.updated == updated }
        }
    }

    /// An earlier version never resolves a missing image, CSS file or link from today's publication.
    struct Archive: Sendable {
        let files: [String: String]
        let binary: [String: OCValue]

        init?(_ raw: OCValue, artifact: String, version: Int) {
            guard raw["found"].bool == true, raw["artifactID"].string == artifact,
                  raw["revision"].int == version else { return nil }
            files = raw["files"].object.compactMapValues(\.string)
            binary = raw["binaryFiles"].object
        }

        func read(_ path: String) async throws -> Data {
            guard OCArtifactPath.components(path) != nil else { throw URLError(.fileDoesNotExist) }
            if let text = files[path] { return Data(text.utf8) }
            if let base64 = binary[path]?["base64"].string, let data = Data(base64Encoded: base64),
               data.count == binary[path]?["bytes"].int { return data }
            throw URLError(.fileDoesNotExist)
        }
    }

    static func confirms(_ output: OCValue, stored: Index, target: Target, choice: String?, feedback: Bool) -> Bool {
        guard let active = stored.versions.first(where: { $0.number == target.version && $0.updated == target.updated }) else {
            return false
        }
        let expectedStatus: Status = feedback ? .changes : .approved
        let receipt = output["receipt"]
        if receipt != .null {
            guard receipt["revision"].int == target.version, receipt["updated"].int == target.updated,
                  receipt["kind"].string == (feedback ? "changes" : "approve"),
                  receipt["choice"] == (choice.map(OCValue.string) ?? .null),
                  let id = receipt["messageID"].string, id.hasPrefix("msg_"),
                  let superseded = receipt["superseded"].bool else { return false }
            if superseded { return id != active.decisionID }
            guard id == active.decisionID else { return false }
        }
        return active.status == expectedStatus && active.choice == choice
    }
}

extension OCArtifactLibrary {
    func mockupReviews(at location: OCMockupReview.Location) async throws -> OCMockupReview.Index {
        do {
            let output = try await reviewRPC("getReview", directory: location.directory, input: ["artifactID": .string(location.artifact)])
            return .init(output, session: location.session)
        } catch let error as OCError where error.rpcUnavailable {
            return .init()
        }
    }

    func mockupRevision(at location: OCMockupReview.Location, version: Int) async throws -> OCMockupReview.Archive {
        let output = try await reviewRPC("getRevision", directory: location.directory, input: [
            "artifactID": .string(location.artifact), "revision": .number(Decimal(version))
        ])
        guard let archive = OCMockupReview.Archive(output, artifact: location.artifact, version: version) else {
            throw OCError("OpenCode couldn’t verify the files for this version.")
        }
        return archive
    }

    func decideMockup(_ target: OCMockupReview.Target, session: String, choice: String? = nil,
                      feedback: OCSentComments? = nil) async throws -> OCMockupReview.Index {
        var input: OCValue = [
            "artifactID": .string(target.artifact), "revision": .number(Decimal(target.version)),
            "updated": .number(Decimal(target.updated)), "kind": feedback == nil ? "approve" : "changes"
        ]
        if let choice { input["choice"] = .string(choice) }
        if let previous = target.decisionID { input["expectedDecisionID"] = .string(previous) }
        if let feedback {
            input["feedback"] = ["text": .string(feedback.prompt), "metadata": [OCSentComments.key: feedback.metadata]]
        }
        let output: OCValue
        do { output = try await reviewRPC("submitReview", directory: target.directory, input: input) }
        catch let error as OCError where error.reviewNotAdmitted { throw OCMockupReview.NotAdmitted() }
        let result = OCMockupReview.Index(output, session: session)
        guard OCMockupReview.confirms(output, stored: result, target: target, choice: choice, feedback: feedback != nil) else {
            throw OCError("OpenCode couldn’t confirm this mockup decision.")
        }
        return result
    }

    private func reviewRPC(_ method: String, directory: String, input: OCValue) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/unbound.artifacts/" + method, body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}
