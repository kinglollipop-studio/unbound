import SwiftUI

/// Only OpenCode's own built-ins can use a stock component guide. A local
/// package can reuse an identifier, and its path may be private.
struct OCServerComponent: Identifiable, Sendable {
    struct Guide: Decodable, Sendable {
        let title, summary: String

        static let catalog: [String: Self] = {
            guard let url = Bundle.module.url(forResource: "stock-component-guides", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let result = try? JSONDecoder().decode([String: Self].self, from: data) else { return [:] }
            return result
        }()
    }

    let id: String
    let builtIn: Bool
    let guide: Guide
    let status: String
    let active, failed: Bool
    let version: String?
    /// Says where a package came from. Never shown or searched when it could hold a sign-in.
    let package: String?
    let error: String?
    private let folder: String?

    init(_ row: OCValue) {
        let name = row["id"].string ?? ""
        // A package's scope, as in "@author/tools", is part of its name. Anything else with a slash could be a private path.
        let parts = name.hasPrefix("@") ? name.dropFirst().split(separator: "/", omittingEmptySubsequences: false) : [name[...]]
        id = name.utf8.count <= 140 && parts.count == (name.hasPrefix("@") ? 2 : 1) && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
        } ? name : ""
        let source = row["source"]["type"].string
        builtIn = source == "builtin"
        let state = row["state"]["status"].string
        failed = state == "failed"
        active = state == "active"
        version = row["source"]["version"].string
        package = source == "package" ? row["source"]["target"].string : nil
        folder = source == "local" ? row["source"]["path"].string : nil
        error = row["state"]["error"].string.flatMap { $0.isEmpty ? nil : $0 }
        status = switch state {
        case "failed": "Couldn’t load"
        case "active": builtIn ? "Active" : "Installed"
        case "pending": "Loading…"
        case "disabled": "Disabled"
        default: "Status unavailable"
        }
        if builtIn, let known = Guide.catalog[id] {
            guide = known
        } else if source == "local", id == "unbound-role-selector" {
            guide = Guide(title: "Coordinator and worker instructions",
                          summary: "Gives the conversation coordinator and each delegated worker the instructions for their role.")
        } else {
            let summary = switch source {
            case "builtin": "Included in this version of OpenCode."
            case "local": "Loaded from a file on your OpenCode server."
            case "sdk": "Provided by the app that started OpenCode."
            default: "Added in your OpenCode server’s settings."
            }
            guide = Guide(title: id.isEmpty ? (builtIn ? "OpenCode component" : "Server plugin") : builtIn ? id : Self.words(id),
                          summary: summary)
        }
    }

    func matches(_ query: String, skills: [OCConnectionSkill] = []) -> Bool {
        let added = self.skills(in: skills)
        let fields = [id, title(adding: added), summary(adding: added)] + added.map(\.title)
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedStandardContains(term) }
        }
    }

    /// "quiet-alerts" reads "Quiet Alerts".
    static func words(_ name: String) -> String {
        let short: Set<String> = ["ai", "api", "cli", "ios", "llm", "mcp", "pdf", "pr", "sql", "ui", "ux"]
        return (name.split(separator: "/").last ?? "").split { "-_.".contains($0) }.map { word in
            if short.contains(word.lowercased()) { return word.lowercased() == "ios" ? "iOS" : word.uppercased() }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// OpenCode doesn't say which plugin added a skill, but a skill's file lies in its plugin's folder.
    func skills(in all: [OCConnectionSkill]) -> [OCConnectionSkill] {
        guard !builtIn, !id.isEmpty else { return [] }
        return all.filter { skill in
            if skill.id == id { return true }
            guard let path = skill.path, path.hasPrefix("/") else { return false }
            if let folder, folder.count > 1 {
                return path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
            }
            return package.map { !$0.isEmpty && path.contains("/npm/" + $0 + "/") } ?? false
        }
    }

    /// OpenCode reports only a plugin's ID, so its own words come from the skill it is named after.
    func title(adding skills: [OCConnectionSkill]) -> String {
        guard !described, let own = skills.first(where: { $0.id == id }) else { return guide.title }
        return own.title
    }

    func summary(adding skills: [OCConnectionSkill]) -> String {
        guard !described, !skills.isEmpty else { return guide.summary }
        if let own = skills.first(where: { $0.id == id }) ?? (skills.count == 1 ? skills.first : nil),
           !own.summary.description.isEmpty {
            let lead = own.summary.name + ": ", text = own.summary.description
            guard text.hasPrefix(lead) else { return text }
            let rest = text.dropFirst(lead.count)
            return rest.prefix(1).uppercased() + rest.dropFirst()
        }
        var names = skills.prefix(3).map(\.title)
        if skills.count > 3 { names.append("\(skills.count - 3) more") }
        return "Adds " + names.formatted(.list(type: .and)) + "."
    }

    /// Unbound's own part that comes with the server, which the app knows by name.
    private var described: Bool { builtIn || id == "unbound-role-selector" }

    /// A package address without a name or password in it. One that can't be read isn't shown.
    var shownPackage: String? {
        guard let package, package.contains("://") else { return package }
        guard let url = URLComponents(string: package), url.user == nil, url.password == nil else { return nil }
        return package
    }

    /// The same plugin in a later reading. An address that isn't shown leaves the name empty, so the folder counts too.
    func isSame(as other: Self) -> Bool {
        builtIn == other.builtIn && id == other.id && package == other.package && folder == other.folder
    }

    func current(in inventory: [Self]?) -> Self? {
        guard let inventory else { return self }
        return inventory.first { $0.isSame(as: self) }
    }

    var artwork: OCPluginArtwork {
        if id == "unbound-role-selector" { return .init(symbol: "person.2.fill", detail: "text.bubble", colors: .azure) }
        let words = Set(guide.title.lowercased().split(separator: " ").map(String.init))
        if !words.isDisjoint(with: ["design", "art", "brand", "theme", "ui", "ux"]) {
            return .init(symbol: "paintbrush.pointed.fill", detail: "sparkles", colors: .rose)
        }
        if !words.isDisjoint(with: ["memory", "mem"]) {
            return .init(symbol: "brain.head.profile", detail: "bookmark", colors: .leafy)
        }
        return .init(symbol: "puzzlepiece.extension.fill", detail: "server.rack", colors: .slate)
    }

    var provider: String? {
        guard builtIn, Guide.catalog[id] != nil, id.hasPrefix("opencode.provider.") else { return nil }
        let key = String(id.dropFirst("opencode.provider.".count)).replacingOccurrences(of: ".", with: "-")
        return key == "chatgpt" ? "openai-chatgpt" : key
    }

    var icon: String {
        if id.hasPrefix("opencode.config.") { return "slider.horizontal.3" }
        if id.hasPrefix("opencode.tool") { return "wrench.and.screwdriver" }
        if id.hasPrefix("opencode.vcs.") { return "arrow.triangle.branch" }
        if id.hasPrefix("opencode.websearch.") { return "globe" }
        if id.hasPrefix("opencode.prompt.") { return "text.bubble" }
        return provider == nil ? "shippingbox" : "cpu"
    }
}

/// The parts OpenCode itself brings.
struct OCServerComponents: View {
    let items: [OCServerComponent]
    let searching: Bool
    @State private var expanded = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let failed = items.filter(\.failed).count
            let title = "Included with OpenCode (\(items.count))"
            if searching && items.count <= 6 {
                Text(title).font(.subheadline.weight(.semibold))
                list(items)
            } else {
                DisclosureGroup(isExpanded: $expanded) {
                    list(items).padding(.top, 10)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.subheadline.weight(.semibold))
                        if failed > 0 {
                            Text("\(failed) couldn’t load").font(.footnote).foregroundStyle(palette.warn)
                        }
                    }
                }
                .accessibilityIdentifier("plugins.stock.components")
            }
        }
        .padding(16).background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
    }

    private func list(_ rows: [OCServerComponent]) -> some View {
        LazyVStack(alignment: .leading, spacing: 15) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 12) {
                    if let key = row.provider, let guide = OCProviderGuide.catalog[key] {
                        OCProviderIcon(id: key, name: guide.name, guide: guide, verified: true, size: 34)
                    } else {
                        Image(systemName: row.icon).font(.body).foregroundStyle(palette.accentInk)
                            .frame(width: 34, height: 34)
                            .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.guide.title).font(.subheadline.weight(.medium))
                        Text(verbatim: row.guide.summary).font(.subheadline).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: row.status).font(.caption)
                            .foregroundStyle(row.failed ? palette.warn : palette.muted)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("plugins.component." + row.id)
            }
        }
    }
}

/// Details of a plugin that the server runs without being on the app's list.
struct OCServerPluginDetail: View {
    let api: OCAPI
    let directory: String
    let opened: OCServerComponent
    let skills: [OCConnectionSkill]
    let state: OCPluginCatalogState
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let current = opened.current(in: state.snapshot?.unlisted)
        let item = current ?? opened
        let added = item.skills(in: skills)
        let active = current?.active == true
        let failed = current?.failed == true
        Form {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    OCPluginIllustration(title: item.title(adding: added), artwork: item.artwork).padding(.bottom, 8)
                    Text(verbatim: item.title(adding: added)).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    if let version = item.version, !version.isEmpty {
                        Text("Version \(version)").font(.subheadline).foregroundStyle(palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                Text(verbatim: item.summary(adding: added)).fixedSize(horizontal: false, vertical: true)
            }
            if !added.isEmpty {
                Section("Included skills (\(added.count))") {
                    ForEach(added) { skill in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: skill.title).font(.headline)
                            if !skill.summary.description.isEmpty {
                                Text(verbatim: skill.summary.description).foregroundStyle(palette.muted).font(.subheadline)
                            }
                        }
                        .padding(.vertical, 5)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Section("What to know") {
                if current != nil {
                    Label("Runs on your OpenCode server", systemImage: "server.rack").font(.subheadline.weight(.medium))
                }
                Text("It was added on the server and doesn’t come with Unbound, so it can’t be updated or removed here.")
                    .font(.subheadline)
                if let package = item.shownPackage {
                    DisclosureGroup("Package version") {
                        Text(verbatim: package).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if failed, let error = item.error {
                Section("What OpenCode reported") {
                    Text(verbatim: error).font(.subheadline).textSelection(.enabled)
                }
            }
        }
        .ocForm()
        .navigationTitle("Plugin details")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                if let issue = state.issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(palette.warn)
                        .accessibilityIdentifier("plugin.issue")
                }
                HStack(spacing: 10) {
                    Label(current?.status ?? "No longer listed by OpenCode",
                          systemImage: active ? "checkmark.circle.fill" : "info.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(active ? palette.ok : failed ? palette.warn : palette.muted)
                        .accessibilityIdentifier("plugin.status")
                    if state.checking { ProgressView().controlSize(.small).accessibilityLabel("Checking") }
                }
                .frame(minHeight: 44)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    if state.readIssue == nil { state.clearIssue() }
                    Task { await state.refresh(api, directory: directory, force: true) }
                }
                .accessibilityIdentifier("plugin.refresh")
            }
        }
        .ocOnEscape { dismiss() }
    }
}
