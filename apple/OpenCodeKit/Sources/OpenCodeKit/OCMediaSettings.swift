import Foundation

/// Which models make pictures and videos, and whether OpenCode asks first. Everything is a setting of OpenCode's own.
struct OCMediaSettings: Sendable, Equatable {
    let file: OCFile
    let configured: OCValue
    /// The main settings under a project's own.
    let main: OCValue?
    let models: [OCMadeKind: [OCModelOption]]
    /// What Always allow saved for videos in this project. It answers for the owner whenever OpenCode would ask.
    var saved: [OCSavedPermission] = []
    var grantsKnown = true

    static let lengths = [6, 10, 15]

    // MARK: Reading

    static func read(_ api: OCAPI, project: String?) async throws -> Self {
        let config = OCGlobalConfig(api: api)
        let file = try await config.file(project: project)
        let main = project == nil ? nil : try await config.file().document.value
        async let pictures = models(api, kind: .picture, directory: file.directory)
        async let videos = models(api, kind: .video, directory: file.directory)
        async let saved = project == nil ? [] : OCSavedPermissionClient.list(api, directory: file.directory).filter { allowsVideos($0) }
        return try await Self(file: file, configured: file.document.value, main: main,
                              models: [.picture: pictures, .video: videos], saved: saved)
    }

    /// Only models from providers that are signed in. OpenCode leaves these out of its usual list, which is for chats.
    static func models(_ api: OCAPI, kind: OCMadeKind, directory: String) async throws -> [OCModelOption] {
        var query = OCAPI.location(directory)
        query["types"] = kind.rawValue
        let rows = try await api.get("/api/model", query: query)["data"].array
        return rows.filter { $0["type"].string == kind.rawValue }.compactMap(OCModelOption.init(native:))
    }

    private func own(_ kind: OCMadeKind) -> OCValue { configured["experimental"][kind.setting] }

    /// OpenCode takes the last file that has the setting, whole.
    private func value(_ kind: OCMadeKind) -> OCValue {
        own(kind) == .null ? main?["experimental"][kind.setting] ?? .null : own(kind)
    }

    func model(_ kind: OCMadeKind) -> OCModelReference? { OCModelReference(configured: value(kind)["model"]) }

    /// The length counts only together with a model.
    var seconds: Int? { model(.video) == nil ? nil : value(.video)["duration"].int }

    private static func allowsVideos(_ row: OCSavedPermission) -> Bool { OCWildcard.overlaps(row.action, OCMadeKind.video.tool) }

    private var savedForVideoOnly: [OCSavedPermission] { saved.filter { $0.action.lowercased() == OCMadeKind.video.tool } }

    private var rules: [OCPermissionRule] { Self.rules(main) + Self.rules(configured) }

    private static func rules(_ value: OCValue?) -> [OCPermissionRule] {
        value?["permissions"].array.compactMap(OCPermissionRule.init) ?? []
    }

    /// The rule for every model that counts, and the ones for single models after it. The last rule that fits wins,
    /// and OpenCode’s own list starts by allowing everything.
    private static func inForce(_ rules: [OCPermissionRule], _ kind: OCMadeKind) -> (every: OCPermissionEffect, some: [OCPermissionRule]) {
        let fitting = rules.filter { OCWildcard.overlaps($0.action, kind.tool) }
        let every = fitting.lastIndex { $0.resource == "*" || $0.resource == "**" }
        let some = Array(fitting[(every.map { $0 + 1 } ?? 0)...])
        return (every.map { fitting[$0].effect } ?? .allow, some.enumerated().filter { index, rule in
            !some[(index + 1)...].contains { $0.resource == rule.resource }
        }.map(\.element))
    }

    /// The most that any model may do, so nothing here looks stricter than it is.
    private static func effect(_ rules: [OCPermissionRule], _ kind: OCMadeKind) -> OCPermissionEffect {
        let found = inForce(rules, kind)
        return ([found.every] + found.some.map(\.effect)).min { $0.strictness < $1.strictness } ?? found.every
    }

    func effect(_ kind: OCMadeKind) -> OCPermissionEffect { Self.effect(rules, kind) }

    var asksFirst: Bool { effect(.video) == .ask && grantsKnown && saved.isEmpty }

    /// Agents whose own rules allow more than what is chosen here. OpenCode reads those last.
    func freerAgents(_ kind: OCMadeKind) -> [String] {
        let names = Set((main?["agents"].object ?? [:]).keys).union(configured["agents"].object.keys)
        return names.filter { name in
            let own = Self.rules(main?["agents"][name]) + Self.rules(configured["agents"][name])
            return Self.effect(rules + own, kind).strictness < effect(kind).strictness
        }.sorted()
    }

    func isOn(_ kind: OCMadeKind) -> Bool { value(kind).bool != false && effect(kind) != .deny }

    /// The project has a choice of its own here. A saved Always allow is one too.
    var differs: Bool {
        main != nil && (!savedForVideoOnly.isEmpty || OCMadeKind.allCases.contains { own($0) != .null }
            || configured["permissions"].array.compactMap(OCPermissionRule.init).contains { OCMadeKind(tool: $0.action) != nil })
    }

    func name(_ reference: OCModelReference, _ kind: OCMadeKind) -> String {
        let option = models[kind]?.first { $0.id == reference.key }
        return (option?.name ?? reference.readable) + (reference.variant.map { " " + $0.capitalized } ?? "")
    }

    /// The length OpenCode uses for a video that was asked for without one.
    static func length(for model: OCModelReference, in entries: [OCValue]) -> Int? {
        let value = entries.filter { $0["type"].string == "document" }
            .map { $0["info"]["experimental"][OCMadeKind.video.setting] }.last { $0 != .null } ?? .null
        return OCModelReference(configured: value["model"])?.key == model.key ? value["duration"].int : nil
    }

    // MARK: Changing

    enum Change: Sendable, Equatable {
        case on(OCMadeKind, Bool), asks(Bool), model(OCMadeKind, OCModelReference?), length(Int?), sameAsMain
    }

    enum GrantCheck: Sendable, Equatable {
        case allVideo, exactVideo

        func covers(_ row: OCSavedPermission) -> Bool {
            switch self {
            case .allVideo: OCMediaSettings.allowsVideos(row)
            case .exactVideo: row.action.lowercased() == OCMadeKind.video.tool
            }
        }
    }

    struct GrantIssue: LocalizedError {
        let file: OCFile
        let check: GrantCheck
        var active: [OCSavedPermission]?
        let additionalProblem: String

        var errorDescription: String? { additionalProblem }
    }

    struct Edit: Sendable, Equatable {
        let change: Change
        let main: OCValue?
        let revokes: [OCSavedPermission]

        var grantCheck: GrantCheck? {
            guard main != nil else { return nil }
            if [.asks(true), .on(.video, true)].contains(change) { return .allVideo }
            return change == .sameAsMain ? .exactVideo : nil
        }

        func save(_ file: OCFile, api: OCAPI) async throws -> OCSettingsSaveReceipt {
            let baseline = try OCMediaSettings(file: file, configured: file.document.value, main: main, models: [:])
            let data = try baseline.edited(change)
            let saved = data == (file.original ?? Data()) ? try await file.verifyUnchanged(api: api)
                : try await file.write(data, api: api, reportUnconfirmed: true)
            return try await finish(saved, api: api)
        }

        func finish(_ file: OCFile, api: OCAPI) async throws -> OCSettingsSaveReceipt {
            guard let grantCheck else { return .init(file: file) }
            func grants() async throws -> [OCSavedPermission] {
                try await OCSavedPermissionClient.list(api, directory: file.directory).filter(OCMediaSettings.allowsVideos)
            }
            var active: [OCSavedPermission]?
            do {
                let observed = try await grants()
                active = observed
                let reviewed = revokes.filter(observed.contains)
                for row in reviewed {
                    try await OCSavedPermissionClient.revoke(row, api: api, directory: file.directory, allowMissing: true)
                }
                if !reviewed.isEmpty { active = try await grants() }
            } catch {
                if let fresh = try? await grants() {
                    if !fresh.contains(where: grantCheck.covers) { return .init(file: file, videoGrants: fresh) }
                    active = fresh
                }
                let problem = await OCServerSelection.explain(error)
                throw GrantIssue(file: file, check: grantCheck, active: active, additionalProblem: String(localized:
                    "The file was saved, but the change to Always Allow could not be confirmed. \(problem)"))
            }
            if active?.contains(where: grantCheck.covers) == true {
                throw GrantIssue(file: file, check: grantCheck, active: active, additionalProblem: String(localized:
                    "The file was saved, but a saved Always Allow still covers videos. Review the grant before removing it."))
            }
            return .init(file: file, videoGrants: active)
        }
    }

    func edit(_ change: Change) -> Edit {
        // Ask first removes every grant that also covers video. Use main Settings removes only exact video grants.
        let ended = [.asks(true), .on(.video, true)].contains(change) ? saved : change == .sameAsMain ? savedForVideoOnly : []
        return Edit(change: change, main: main, revokes: ended)
    }

    func displaying(_ file: OCFile, after removals: [OCSavedPermission]) throws -> Self {
        try .init(file: file, configured: file.document.value, main: main, models: models,
                  saved: saved.filter { !removals.contains($0) }, grantsKnown: grantsKnown)
    }

    func projecting(_ edit: Edit) throws -> Self {
        let bytes = try edited(edit.change)
        var projected = try displaying(.init(directory: file.directory, name: file.name, original: bytes), after: edit.revokes)
        if edit.grantCheck != nil { projected.grantsKnown = true }
        return projected
    }

    func edited(_ change: Change) throws -> Data {
        var document = try file.document
        func set(_ value: OCValue?, for kind: OCMadeKind) throws {
            let path = ["experimental", kind.setting]
            guard value != nil || document.value["experimental"][kind.setting] != .null else { return }
            let target = value == nil ? OCJSONDocument.removal(of: path, in: document.value) : path
            document = try OCJSONDocument(document.editing(target, value: value))
        }
        func rule(_ kind: OCMadeKind, _ effect: OCPermissionEffect) throws {
            // Stricter choices for single models stay. Everything goes to the end, where no other rule can undo it.
            let kept = Self.inForce(rules, kind).some.filter { effect != .deny || $0.effect == .deny }.map { rule in
                OCPermissionRule(action: kind.tool, resource: rule.resource,
                                 effect: rule.effect.strictness < effect.strictness ? effect : rule.effect)
            }.drop { effect != .deny && $0.effect == effect }
            try clear(kind)
            for rule in [.init(action: kind.tool, resource: "*", effect: effect)] + kept {
                document = try OCJSONDocument(document.appending(rule.raw, to: ["permissions"]))
            }
        }
        func clear(_ kind: OCMadeKind) throws {
            while let row = document.value["permissions"].array.last(where: { OCPermissionRule($0)?.action == kind.tool }) {
                document = try OCJSONDocument(document.changing(row, to: nil, at: ["permissions"]))
            }
        }
        switch change {
        case let .on(kind, on):
            // A permission keeps the chosen model for the next time.
            if on, value(kind).bool == false { try set(.bool(true), for: kind) }
            // A video can cost money, so turning them on starts with asking.
            try rule(kind, on ? kind == .video ? .ask : .allow : .deny)
        case let .asks(asks):
            try rule(.video, asks ? .ask : .allow)
        case let .model(kind, model):
            var fields = value(kind).object
            fields["model"] = model.map { $0.configured(preserving: fields["model"] ?? .null) }
            if model == nil { fields["duration"] = nil }
            // Automatic in a project has to be written down, or the main settings would count.
            let automatic: OCValue? = main?["experimental"][kind.setting] ?? .null == .null ? nil : .bool(true)
            try set(fields.isEmpty ? automatic : .object(fields), for: kind)
        case let .length(seconds):
            var fields = value(.video).object
            fields["duration"] = seconds.map { .number(Decimal($0)) }
            try set(fields.isEmpty ? nil : .object(fields), for: .video)
        case .sameAsMain:
            for kind in OCMadeKind.allCases {
                try set(nil, for: kind)
                try clear(kind)
            }
        }
        return document.bytes
    }

    func save(_ change: Change, api: OCAPI) async throws {
        _ = try await edit(change).save(file, api: api)
    }
}
