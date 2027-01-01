import Foundation

/// Presentation only. The server owns the session, parent, title, model,
/// working directory and permissions. A child can inherit arbitrary metadata.
struct OCSidebarPresentation: Equatable, Sendable {
    static let key = "unbound.sidebar"
    var icon = "number"
    var color = "gray"
    var primary = false
    var pinned = false
    var order = 0
    // A sidebar placement only. Multiple conversations can share an OpenCode
    // project ID, so renaming that project to move a row would affect siblings.
    var project: Bool?
    /// A few words the owner wrote about the channel. Empty when there are none.
    var about = ""

    init(icon: String = "number", color: String = "gray", primary: Bool = false, pinned: Bool = false, order: Int = 0) {
        self.icon = icon
        self.color = color
        self.primary = primary
        self.pinned = pinned
        self.order = order
    }

    init(session: OCSession) {
        let data = session.raw["metadata"][Self.key]
        if let name = data["icon"].string, !name.isEmpty { icon = name }
        if let tint = data["color"].string { color = tint }
        primary = session.isSidebarRoot && data["primary"].bool == true
        pinned = session.isSidebarRoot && data["pinned"].bool == true
        order = data["order"].int ?? 0
        project = session.isSidebarRoot ? data["project"].bool : nil
        about = session.isSidebarRoot ? Self.trimmed(data["description"].string ?? "") : ""
    }

    /// Pinned or unpinned, at the end of the rows it joins.
    func togglingPin(among others: [OCSidebarPresentation]) -> Self {
        var change = self
        change.pinned.toggle()
        change.order = (others.filter { $0.pinned == change.pinned }.map(\.order).max() ?? 0).addingReportingOverflow(1).partialValue
        return change
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    func metadata(merging old: OCValue = .null) -> OCValue {
        var fields = old.object
        var look = old[Self.key].object
        look["icon"] = .string(icon)
        look["color"] = .string(color)
        look["primary"] = .bool(primary)
        look["pinned"] = .bool(pinned)
        look["order"] = .number(Decimal(order))
        look["project"] = project.map(OCValue.bool)
        let about = Self.trimmed(self.about)
        look["description"] = about.isEmpty ? nil : .string(about)
        fields[Self.key] = .object(look)
        return .object(fields)
    }
}

extension OCSession {
    // OpenCode forks have no parentID and copy the source session's metadata.
    var isSidebarRoot: Bool { parentID == nil && raw["fork"] == .null }

    var isSidebarChannel: Bool {
        guard isSidebarRoot else { return false }
        let data = raw["metadata"][OCSidebarPresentation.key]
        return data["icon"].string?.isEmpty == false || data["color"].string?.isEmpty == false
            || data["primary"].bool != nil || data["pinned"].bool != nil || data["order"].int != nil
    }

    var appearance: OCSidebarPresentation { OCSidebarPresentation(session:self) }
    var sidebarTitle: String { appearance.primary ? "Everything" : displayName }
    var settingsBadgeIcon: String {
        if let icon = raw["metadata"][OCSidebarPresentation.key]["icon"].string, !icon.isEmpty { return icon }
        return appearance.project == true ? "folder" : appearance.icon
    }

    /// A freshly paired OpenCode server can already have named or Git-backed
    /// projects, before any conversation has Unbound sidebar metadata.
    func belongsInProjects(catalog: Set<String>) -> Bool {
        guard isSidebarRoot, !appearance.primary else { return false }
        if let placement = appearance.project { return placement }
        return projectID.map(catalog.contains) ?? false
    }
}

/// The main row and channel branches have a stable order even while other
/// sessions stream. Other root sessions stay available to search and browse.
struct OCSidebarSections {
    let primary: OCSession?
    let channels: [OCSession]
    let others: [OCSession]
    let archivedTasks: [OCSession]

    init(_ sessions: [OCSession], search: String = "") {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        func matches(_ row: OCSession) -> Bool {
            query.isEmpty || row.sidebarTitle.localizedStandardContains(query)
                || row.title.localizedStandardContains(query) || row.directory?.localizedStandardContains(query) == true
                || row.appearance.about.localizedStandardContains(query)
        }
        let roots = sessions.filter { $0.parentID == nil }
        archivedTasks = sessions.filter { $0.parentID != nil && $0.archivedAt != nil && matches($0) }
        let projects = roots.filter(\.isSidebarChannel)
        let root = projects.first { $0.appearance.primary }
        primary = root.flatMap { matches($0) ? $0 : nil }
        if projects.isEmpty {
            channels = roots.filter(matches)
            others = []
            return
        }
        channels = Self.ordered(projects.filter { $0.id != root?.id && matches($0) })
        others = roots.filter { !$0.isSidebarChannel && matches($0) }
    }

    static func projects(in sessions: [OCSession], catalog: Set<String>) -> [OCSession] {
        ordered(sessions.filter { $0.belongsInProjects(catalog: catalog) })
    }

    private static func ordered(_ sessions: [OCSession]) -> [OCSession] {
        // Read once per row. Views ask for this order with every live event, and a sort compares each row many times.
        let rows = sessions.map { (session: $0, look: $0.appearance, created: $0.createdAt ?? .distantPast) }
        return rows.sorted { a, b in
            if a.look.pinned != b.look.pinned { return a.look.pinned }
            if a.look.order != b.look.order { return a.look.order < b.look.order }
            if a.created != b.created { return a.created > b.created }
            return a.session.id < b.session.id
        }.map(\.session)
    }
}

extension OCSession {
    /// The settings button has the name of what it opens.
    var settingsTitle: String {
        if parentID != nil { return "Task settings" }
        return appearance.project == true ? "Project settings" : "Channel settings"
    }
}
