import Foundation
import SwiftUI

struct OCPlugin: Decodable, Equatable, Identifiable, Sendable {
    let id, title, summary, source, version, target, pin, publisher, notice: String
    var logo: String?
    var bundleSHA256: String?
    var category: String? = nil
    var previousVersions: [PreviousVersion]? = nil
    var whatsNew: String? = nil

    struct PreviousVersion: Decodable, Equatable, Sendable {
        let target, pin, version: String
    }
    private var bundledPackage: OCPluginBundle.Package? { .init(id: id) }
    var isBundled: Bool { bundledPackage != nil || bundleSHA256 != nil }
    var bundle: OCPluginBundle? { .init(plugin: self) }
    var isCoordinator: Bool { id == "unbound.coordinator" }
    /// Plugins without a category are listed with all plugins and under Plugins only.
    func visible(in category: OCConnectionCategory) -> Bool {
        category == .all || category == .plugins || self.category == category.rawValue
    }
    // Only promote package pins that have been exercised against these OpenCode releases.
    static let testedVersions = ["2.6.6", "2.6.7", "2.7.0"]
    static let testedReleases = testedVersions.formatted(.list(type: .or))
    static func isTested(_ version: String?) -> Bool { version.map(testedVersions.contains) ?? false }
    static let catalog: [Self] = {
        guard let url = Bundle.module.url(forResource: "stock-plugins", withExtension: "json"),
              let all = try? JSONDecoder().decode([Self].self, from: Data(contentsOf: url)),
              Set(all.map(\.id)).count == all.count, Set(all.map(\.target)).count == all.count else { return [] }
        return all.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }()

    enum Status: String, Equatable {
        case available = "Install", installed = "Installed", waiting = "Configured"
        case removing = "Removal pending"
        case failed = "Failed to load", other = "Managed elsewhere"
        case updateAvailable = "Update available", differentVersion = "Different version"
        var canRemove: Bool {
            switch self {
            case .installed, .waiting, .failed, .updateAvailable, .differentVersion: true
            case .available, .removing, .other: false
            }
        }
    }

    func matches(_ text: String) -> Bool {
        var fields = [id, title, target, summary, publisher] + OpenCodeBundledSkill.included(in: self).map(\.title)
        if let guide { fields += [guide.author, guide.example] }
        return text.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedStandardContains(term) }
        }
    }

    func related(_ entry: OCValue) -> Bool {
        let oldTuple = isCoordinator ? entry.array.first?.string : nil
        guard let raw = entry.string ?? entry["package"].string ?? oldTuple else { return false }
        let key = raw.hasPrefix("-") ? String(raw.dropFirst()) : raw
        if key == target || key == id || previousVersions?.contains(where: { $0.target == key }) == true { return true }
        if isCoordinator && Self.coordinatorReference(key) { return true }
        if bundledPackage?.namesArchive(key) == true { return true }
        if target.hasPrefix("github:") {
            let parts = target.components(separatedBy:"::path:")
            let repo = String(parts[0].dropFirst("github:".count).prefix { $0 != "#" })
            let candidate = key.components(separatedBy:"::path:")
            let reference = String(candidate[0].prefix { $0 != "#" }).lowercased()
            let names = ["github:" + repo.lowercased(), "github.com/" + repo.lowercased()]
            let matches = reference == names[0] || reference.hasSuffix("/" + names[1]) ||
                reference.hasSuffix("/" + names[1] + ".git")
            return matches && parts.dropFirst().elementsEqual(candidate.dropFirst())
        }
        if let split = target.lastIndex(of: "@") {
            let name = target[..<split]
            if key == name || key.hasPrefix(name + "@") { return true }
        }
        if let git = target.range(of: "github.com/") {
            let repo = target[git.upperBound...].components(separatedBy: ".git#")[0]
            return key.localizedCaseInsensitiveContains(repo)
        }
        return false
    }

    private static func coordinatorReference(_ key: String) -> Bool {
        let names = ["@unbound/opencode-coordinator", "unbound-role-selector"]
        if names.contains(where: { key == $0 || key.hasPrefix($0 + "@") }) {
            return true
        }
        let ref = key.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? key
        let path = ref.removingPercentEncoding ?? ref
        let parts = path.split(separator: "/")
        if zip(parts, parts.dropFirst()).contains(where: { $0.0 == "@unbound" && $0.1 == "opencode-coordinator" }) {
            return true
        }
        return parts.contains { part in
            part == "unbound-role-selector" || part.hasPrefix("unbound-role-selector@") ||
                part == "opencode-coordinator-plugin" ||
                (part.hasSuffix(".tgz") &&
                 (part.hasPrefix("unbound-role-selector-") || part.hasPrefix("unbound-opencode-coordinator-")))
        }
    }

    func declaration(in directory: String?) -> OCValue? {
        guard isBundled else { return .string(target) }
        guard let directory, let target = bundle?.target(in: directory) else { return nil }
        return .string(target)
    }

    enum ConfiguredVersion: Equatable {
        case current, previous(PreviousVersion), different
    }

    static func packageTarget(_ entry: OCValue) -> String? {
        entry.string ?? entry["package"].string
    }

    func configuredVersion(of entry: OCValue, directory: String?) -> ConfiguredVersion? {
        guard let raw = Self.packageTarget(entry), !raw.hasPrefix("-") else { return nil }
        if raw == declaration(in: directory)?.string { return .current }
        if let prior = previousVersions?.first(where: { prior in
            if !isBundled { return raw == prior.target }
            guard let directory else { return false }
            return raw == "file:" + directory + "/" + prior.target
        }) { return .previous(prior) }
        return isExplicitAlternate(raw, directory: directory) ? .different : nil
    }

    /// Exact same package family and syntax, not an alias, local project, or a
    /// copy in another directory. Other versions are removable, never updated.
    private func isExplicitAlternate(_ raw: String, directory: String?) -> Bool {
        if isBundled {
            guard let directory, let bundledPackage, raw.hasPrefix("file:" + directory + "/private-packages/") else { return false }
            let parts = raw.dropFirst(("file:" + directory + "/private-packages/").count).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let split = parts[0].lastIndex(of: "-") else { return false }
            let version = parts[0][..<split]
            let digest = parts[0][parts[0].index(after: split)...]
            return !version.isEmpty && digest.utf8.count == 64 &&
                digest.utf8.allSatisfy("0123456789abcdef".utf8.contains) &&
                parts[1] == "unbound-opencode-\(bundledPackage.rawValue)-\(version).tgz"
        }
        if let hash = target.firstIndex(of: "#") {
            let end = target.range(of: "::path:")?.lowerBound ?? target.endIndex
            guard hash < end else { return false }
            let prefix = target[...hash], suffix = target[end...]
            guard raw.hasPrefix(prefix), raw.hasSuffix(suffix), raw.count > prefix.count + suffix.count else { return false }
            let ref = raw.dropFirst(prefix.count).dropLast(suffix.count)
            return !ref.contains(where: { $0 == "#" || $0 == ":" || $0.isWhitespace })
        }
        guard let separator = target.lastIndex(of: "@"), separator != target.startIndex else { return false }
        let prefix = target[...separator]
        guard raw.hasPrefix(prefix) else { return false }
        let release = raw.dropFirst(prefix.count)
        return !release.isEmpty && release.utf8.allSatisfy {
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-+".utf8.contains($0)
        }
    }

    func status(declared: [OCValue], runtime: [OCValue], directory: String? = nil) -> Status {
        let claims = declared.filter(related)
        let active = runtime.filter(matchesRuntime)
        guard !claims.isEmpty || !active.isEmpty else { return .available }
        guard claims.count == 1, let claim = claims.first, active.count < 2 else { return .other }
        let configured: ConfiguredVersion
        if let known = configuredVersion(of: claim, directory: directory) {
            configured = known
        } else if !isCoordinator, let target = Self.packageTarget(claim), !target.hasPrefix("-"),
                  let row = active.first, row["id"].string == id, row["source"]["type"] == "package",
                  row["source"]["target"].string == target, row["state"]["status"] == "active" {
            // Stock confirms this single global declaration is the running
            // package, even when its author chose a different spelling or path.
            configured = .different
        } else {
            return .other
        }
        let knownPin: String?
        switch configured {
        case .current: knownPin = pin
        case .previous(let prior): knownPin = prior.pin
        case .different: knownPin = nil
        }
        let missing: Status = configured == .current ? .waiting
            : knownPin == nil ? .differentVersion : .updateAvailable
        guard let live = active.first else { return missing }
        guard live["source"]["type"] == "package", live["source"]["target"].string == Self.packageTarget(claim),
              live["state"]["status"] != "disabled" else { return .other }
        if let liveID = live["id"].string, !liveID.isEmpty, !matchesRuntimeID(liveID) { return .other }
        if let actualPin = live["source"]["version"].string, let knownPin, !actualPin.isEmpty, actualPin != knownPin {
            return .other
        }
        if live["state"]["status"] == "failed" { return configured == .current ? .failed : missing }
        guard live["state"]["status"] == "active" else { return missing }
        guard matchesRuntimeID(live["id"].string),
              knownPin == nil || live["source"]["version"].string == knownPin else { return .other }
        return configured == .current ? .installed : missing
    }

    func matchesRuntime(_ row: OCValue) -> Bool {
        matchesRuntimeID(row["id"].string) || related(row["source"]["target"]) ||
            (isBundled && related(row["source"]["path"]))
    }

    func matchesRuntimeID(_ runtimeID: String?) -> Bool {
        runtimeID == id || (isCoordinator && runtimeID == "unbound-role-selector")
    }
}

struct OCPluginSnapshot: Sendable {
    let file: OCFile
    let rows: [OCValue]
    let declared: [OCValue]
    let otherDeclarations: [OCValue]
    var serverVersion: String?
    var loadedGlobal: [OCValue] = []

    func canOffer(_ item: OCPlugin) -> Bool {
        guard OCPlugin.isTested(serverVersion), OCPlugin.catalog.contains(item) else { return false }
        // Stock reports one location at a time and cannot condition a plugin
        // replacement on the same settings still being in place. Never offer
        // a second Coordinator based on a partial inventory.
        guard !item.isCoordinator else { return false }
        guard item.isBundled else { return true }
        return item.declaration(in: file.directory) != nil && item.bundle?.archive != nil
    }

    func canRemove(_ item: OCPlugin) -> Bool {
        // A Coordinator that is visible here doesn't rule out a second one
        // under an opaque identity or at another OpenCode location.
        !item.isCoordinator && status(item).canRemove
    }

    func canReload(_ item: OCPlugin) -> Bool {
        guard !item.isCoordinator else { return false }
        let state = status(item)
        return state == .waiting || state == .removing
    }

    func unavailableReason(for item: OCPlugin) -> String? {
        guard status(item) == .available, !canOffer(item) else { return nil }
        if !OCPlugin.isTested(serverVersion) {
            return "New plugins are available on OpenCode \(OCPlugin.testedReleases)."
        }
        if item.isCoordinator {
            return "Unbound can’t verify that adding a Coordinator here won’t add a second one."
        }
        return "This plugin can’t be installed with this OpenCode configuration."
    }

    func listings(installedOnly: Bool) -> [OCPlugin] {
        OCPlugin.catalog.filter { item in
            (!installedOnly && canOffer(item)) || listedAsInstalled(item)
        }
    }

    static func read(_ api: OCAPI, directory: String) async throws -> Self {
        await OCPluginBundle.prepare()
        let configuration = OCGlobalConfig(api: api)
        async let info = api.get("/api/info")
        async let source = configuration.file()
        async let scoped = configuration.entries(directory: directory)
        let response = try await api.get("/api/plugin", query: OCAPI.location(directory))
        guard response["location"]["directory"].string == directory, case let .array(rows) = response["data"] else {
            throw OCError("OpenCode didn’t return plugins for this folder.")
        }
        let file = try await source
        let config = try file.document.value
        if let list = config.object["plugins"], case .array = list {} else if config.object["plugins"] != nil {
            throw OCError("Check the plugins array in OpenCode settings.")
        }
        let globalPath = file.directory + "/" + file.name
        let documents = try await scoped
        let loaded = documents.last { $0["type"] == "document" && $0["path"].string == globalPath }
        let otherDeclarations = documents
            .filter { $0["type"] == "document" && $0["path"].string != globalPath }
            .flatMap { $0["info"]["plugins"].array }
        return try await Self(file: file, rows: rows, declared: config["plugins"].array,
                              otherDeclarations: otherDeclarations, serverVersion: info["version"].string,
                              loadedGlobal: loaded?["info"]["plugins"].array ?? [])
    }

    func status(_ item: OCPlugin) -> OCPlugin.Status {
        guard !otherDeclarations.contains(where: item.related) else { return .other }
        let loaded = loadedGlobal.filter(item.related)
        if !loaded.isEmpty {
            guard loaded.count == 1, let entry = loaded.first else { return .other }
            let loadedStatus = item.status(declared: [entry], runtime: rows, directory: file.directory)
            guard item.configuredVersion(of: entry, directory: file.directory) != nil || loadedStatus.canRemove else { return .other }
            if !declared.contains(where: item.related), loadedStatus.canRemove { return .removing }
        }
        return item.status(declared: declared, runtime: rows, directory: file.directory)
    }

    func configuredEntry(_ item: OCPlugin) -> OCValue? {
        let claims = declared.filter(item.related)
        return claims.count == 1 ? claims.first : nil
    }

    func canUpdate(_ item: OCPlugin) -> Bool {
        canOffer(item) && status(item) == .updateAvailable
    }

    func displayedVersion(_ item: OCPlugin) -> String {
        if let actual = installedVersion(item) { return actual }
        if item.isCoordinator { return String(localized: "Version unknown") }
        if let entry = configuredEntry(item) {
            switch item.configuredVersion(of: entry, directory: file.directory) {
            case .previous(let prior): return prior.version
            case .different: return String(localized: "Different version")
            case .current, nil: break
            }
        }
        return item.version
    }

    func installedVersion(_ item: OCPlugin) -> String? {
        let active = rows.filter(item.matchesRuntime)
        guard active.count == 1, let live = active.first, item.matchesRuntimeID(live["id"].string),
              live["state"]["status"] == "active" else { return nil }
        if let entry = configuredEntry(item),
           case .previous(let prior) = item.configuredVersion(of: entry, directory: file.directory),
           live["source"]["target"].string == OCPlugin.packageTarget(entry) { return prior.version }
        if live["source"]["version"].string == item.pin { return item.version }
        return live["source"]["version"].string
    }

    /// Bundled features intentionally managed outside Connections still work.
    func otherVersion(_ item: OCPlugin) -> String? {
        guard item.isBundled, let version = installedVersion(item), version != item.version else { return nil }
        return version
    }

    /// What runs on the server without being on the app's list.
    var unlisted: [OCServerComponent] {
        rows.filter { row in !OCPlugin.catalog.contains { $0.matchesRuntime(row) } }.map(OCServerComponent.init)
    }

    func runs(_ item: OCPlugin) -> Bool {
        let status = status(item)
        return status == .installed || otherVersion(item) != nil ||
            ((status == .updateAvailable || status == .differentVersion) && installedVersion(item) != nil)
    }

    func listedAsInstalled(_ item: OCPlugin) -> Bool {
        let state = status(item)
        if item.isCoordinator,
           (declared + loadedGlobal + otherDeclarations).contains(where: item.related) { return true }
        return state.canRemove || state == .removing || rows.contains(where: item.matchesRuntime)
    }

    @discardableResult
    func change(_ item: OCPlugin, api: OCAPI, directory: String, install: Bool) async throws -> Self {
        guard OCPlugin.catalog.contains(item), !install || canOffer(item) else {
            throw OCError("This plugin is unavailable for this version of OpenCode.")
        }
        var latest = try await Self.read(api, directory: directory)
        guard file == latest.file,
              let target = item.declaration(in: latest.file.directory),
              install ? (latest.canOffer(item) && latest.status(item) == .available) : latest.canRemove(item) else {
            throw OCError("The configuration changed. Refresh and check the current plugin.", status: 409)
        }
        if install && item.isBundled {
            guard let bundle = item.bundle else { throw OCError("Unbound couldn’t verify the bundled plugin.") }
            try await OCArtifactPlugin.shared.stage(api: api, directory: latest.file.directory, bundle: bundle)
            latest = try await Self.read(api, directory: directory)
            guard file == latest.file, latest.canOffer(item), latest.status(item) == .available else {
                throw OCError("The configuration changed. Refresh and check the current plugin.", status: 409)
            }
        }
        let document = try latest.file.document
        let edited: Data
        if install {
            edited = try latest.insertingPlugin(item, target: target, in: document)
        } else {
            guard let entry = latest.configuredEntry(item) else {
                throw OCError("The configuration changed. Refresh and check the current plugin.", status: 409)
            }
            edited = try document.removing(entry, from: ["plugins"])
        }
        let saved = try await latest.file.write(edited, api: api)
        return try Self(file: saved, rows: latest.rows, declared: saved.document.value["plugins"].array,
                        otherDeclarations: latest.otherDeclarations, serverVersion: latest.serverVersion,
                        loadedGlobal: latest.loadedGlobal)
    }

    /// Run the quiet-hours check after the on-screen hook, without replacing existing declarations.
    func insertingPlugin(_ item: OCPlugin, target: OCValue, in document: OCJSONDocument) throws -> Data {
        if item.id == "unbound.onscreen", let proactive = OCPlugin.unbound("proactive"),
           let before = declared.firstIndex(where: { entry in
               entry.string?.hasPrefix("-") != true && proactive.related(entry)
           }) {
            return try document.inserting(target, at: before, in: ["plugins"])
        }
        return try document.appending(target, to: ["plugins"])
    }
}

struct OCPlugins: View {
    let api: OCAPI
    let directory: String
    let query: String
    let installedOnly: Bool
    let columns: [GridItem]
    let refresh: UUID
    let standalone: Bool
    let category: OCConnectionCategory
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    let state: OCPluginCatalogState
    /// The project's skills, which tell what a plugin that isn't on the app's list adds.
    let skills: [OCConnectionSkill]
    let open: (OCPlugin) -> Void
    let openOther: (OCServerComponent) -> Void
    @State private var expanded = false

    private enum Entry: Identifiable {
        case listed(OCPlugin)
        /// Runs on the server without being on the app's list.
        case other(OCServerComponent, place: Int)

        var id: String {
            switch self {
            case .listed(let item): "listed." + item.id
            case .other(let item, let place): "other.\(place)." + item.id
            }
        }

        var title: String {
            switch self {
            case .listed(let item): item.title
            case .other(let item, _): item.guide.title
            }
        }
    }
    private var snapshot: OCPluginSnapshot? { state.snapshot }
    private var busy: Bool { state.change != nil || catalogs?.reloading == true }

    private func entries(_ others: [OCServerComponent]) -> [Entry] {
        guard let snapshot else { return [] }
        let items = snapshot.listings(installedOnly: installedOnly)
            .filter { $0.matches(query) && $0.visible(in: category) }
        let current = Set(items.filter(snapshot.listedAsInstalled).map(\.id))
        let installed = items.filter { current.contains($0.id) }.map(Entry.listed)
            + others.enumerated().map { Entry.other($1, place: $0) }
        return installed.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            + items.filter { !current.contains($0.id) }.map(Entry.listed)
    }

    var body: some View {
        let issue = state.issue
        let components = (snapshot?.unlisted ?? []).filter { query.isEmpty || $0.matches(query, skills: skills) }
        let listsComponents = category == .all || category == .plugins
        let builtIns = listsComponents ? components.filter(\.builtIn) : []
        let items = entries(listsComponents ? components.filter { !$0.builtIn } : [])
        let empty = items.isEmpty && builtIns.isEmpty && issue == nil && snapshot != nil
        VStack(alignment: .leading, spacing: 8) {
            if standalone || !empty {
                HStack {
                    Text("Plugins").font(.headline)
                    Spacer()
                    if snapshot == nil && issue == nil { ProgressView().controlSize(.small) }
                }
            }
            if standalone && empty && !query.isEmpty {
                Text("No matching plugins.").foregroundStyle(palette.muted)
            }
            if let issue { Text(issue).font(.footnote).foregroundStyle(palette.warn) }
            if (standalone || !items.isEmpty), !installedOnly, let snapshot, !OCPlugin.isTested(snapshot.serverVersion) {
                Text("New plugins are available on OpenCode \(OCPlugin.testedReleases).")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 0) {
                ForEach(items.prefix(expanded || !query.isEmpty || installedOnly ? items.count : 6)) { entry in
                    switch entry {
                    case .listed(let item): row(item)
                    case .other(let item, _): row(item)
                    }
                }
            }
            if !expanded && query.isEmpty && !installedOnly && items.count > 6 {
                Button("Show all \(items.count) plugins") { expanded = true }
                    .frame(maxWidth: .infinity).padding(.vertical, 8).foregroundStyle(palette.muted)
            }
            if !builtIns.isEmpty { OCServerComponents(items: builtIns, searching: !query.isEmpty) }
        }
        .onChange(of: refresh) { state.clearIssue() }
        .task(id: busy || scenePhase != .active ? nil : OCCatalogRead(
            scope: refresh, revision: catalogs?.revision(.plugins, in: directory, including: snapshot?.file.directory)
        )) {
            guard !busy, scenePhase == .active else { return }
            await state.refresh(api, directory: directory)
        }
    }

    private func row(_ item: OCPlugin) -> some View {
        let status = snapshot?.status(item)
        let count = OpenCodeBundledSkill.included(in: item).count
        let change = state.change?.id == item.id ? state.change?.title ?? "Saving" : nil
        return OCPluginListRow(title: item.title, summary: item.summary, count: count, change: change,
                           status: status == .available ? nil : status?.rawValue,
                           installed: status == .installed, failed: status == .failed,
                           action: { open(item) }) {
            OCPluginMark(title: item.title, logo: item.logo, artwork: item.guide?.artwork, size: 40)
        }
        .accessibilityValue(change ?? (status == .available ? "Available" : status?.rawValue ?? ""))
        .accessibilityHint("View plugin details and setup")
        .accessibilityIdentifier("plugins.opencode-extension." + item.id)
    }

    private func row(_ item: OCServerComponent) -> some View {
        let added = item.skills(in: skills)
        return OCPluginListRow(title: item.title(adding: added), summary: item.summary(adding: added), count: added.count, change: nil,
                           status: item.status, installed: item.active, failed: item.failed,
                           action: { openOther(item) }) {
            OCPluginMark(title: item.title(adding: added), artwork: item.artwork, size: 40)
        }
        .accessibilityValue(item.status)
        .accessibilityHint("View plugin details")
        .accessibilityIdentifier("plugins.component." + item.id)
    }
}

/// The one row every plugin has, whether the app offers it or the server brought it.
private struct OCPluginListRow<Mark: View>: View {
    let title, summary: String
    let count: Int
    let change: String?
    let status: String?
    let installed, failed: Bool
    let action: () -> Void
    @ViewBuilder let mark: Mark
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                let layout = size.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 11))
                layout {
                    mark
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: title).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                        Text(verbatim: summary).font(.subheadline).foregroundStyle(palette.muted)
                            .lineLimit(size.isAccessibilitySize ? nil : 2)
                        if count > 0 {
                            Text(count == 1 ? "1 skill" : "\(count) skills")
                                .font(.caption).foregroundStyle(palette.muted)
                        }
                    }
                    if !size.isAccessibilitySize { Spacer(minLength: 4) }
                    if let change {
                        ProgressView().controlSize(.small).accessibilityLabel(change)
                    } else if installed {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.ok)
                    } else if let status {
                        Text(verbatim: status).font(.caption.weight(.medium))
                            .foregroundStyle(failed ? palette.warn : palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                Divider().padding(.leading, 51)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct OCPluginRequirementRow: View {
    let title: LocalizedStringKey
    let symbol: String
    let text: String
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(palette.accentInk)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                Text(verbatim: text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct OCPluginDetail: View {
    static let removalMessage: LocalizedStringKey = "This removes the plugin from the server’s global settings. Projects that add it themselves can still use it."

    static func requirementsHeading(status: OCPlugin.Status?, canOffer: Bool) -> String {
        status == .available && canOffer
            ? String(localized: "Before you install")
            : String(localized: "Requirements")
    }

    nonisolated static func updateNote(for item: OCPlugin, status: OCPlugin.Status?, canUpdate: Bool) -> String? {
        guard canUpdate, status == .updateAvailable,
              let note = item.whatsNew?.trimmingCharacters(in: .whitespacesAndNewlines),
              !note.isEmpty, !note.contains(where: { $0.isNewline }) else { return nil }
        return note
    }

    let api: OCAPI
    let directory: String
    let item: OCPlugin
    let state: OCPluginCatalogState
    var featureTitle: String?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(\.scenePhase) private var phase
    @State private var confirmingRemoval = false

    private var status: OCPlugin.Status? { state.snapshot?.status(item) }
    private var version: String {
        state.snapshot?.displayedVersion(item) ?? item.version
    }
    private var pending: Bool { status == .waiting || status == .removing }
    private var busy: Bool { state.change != nil || catalogs?.reloading == true }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    OCPluginIllustration(title: item.title, logo: item.logo, artwork: item.guide?.artwork)
                        .padding(.bottom, 8)
                    Text(verbatim: featureTitle ?? item.title).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: (item.guide?.author ?? item.publisher) + " · " + version)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                Text(verbatim: item.guide?.overview ?? item.summary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let requirements = item.requirements {
                Section(Self.requirementsHeading(status: status, canOffer: state.snapshot?.canOffer(item) == true)) {
                    OCPluginRequirementRow(title: "Where it runs", symbol: "server.rack", text: requirements.runsOn)
                    if let account = requirements.account {
                        OCPluginRequirementRow(title: "Account", symbol: "person.crop.circle", text: account)
                    }
                    if let key = requirements.key {
                        OCPluginRequirementRow(title: "Key", symbol: "key", text: key)
                    }
                    if let cost = requirements.cost {
                        OCPluginRequirementRow(title: "Cost", symbol: "creditcard", text: cost)
                    }
                }
                .accessibilityIdentifier("plugin.requirements")
            }
            if state.change == nil, state.snapshot?.canReload(item) == true {
                Section {
                    Text(status == .removing ? "Stopping…" : "Starting…")
                    if !state.checking {
                        Text("If this takes a while, reload server settings.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    OCReloadConfiguration(api: api) { state.clearIssue() }.id(status?.rawValue)
                }
            }
            if let guide = item.guide {
                Section("How it works") {
                    Text(verbatim: guide.activation)
                    VStack(alignment: .leading, spacing: 6) {
                        Label(guide.exampleKind == .command ? "OpenCode command" : "Try asking",
                              systemImage: guide.exampleKind == .command ? "terminal" : "text.bubble")
                            .font(.subheadline.weight(.medium)).foregroundStyle(palette.accentInk)
                        Text(verbatim: guide.example)
                            .font(guide.exampleKind == .command ? .body.monospaced() : .body)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 3)
                }
            }
            let skills = OpenCodeBundledSkill.included(in: item)
            if !skills.isEmpty {
                Section {
                    DisclosureGroup("Included skills (\(skills.count))") {
                        ForEach(skills) { skill in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: skill.title).font(.headline)
                                Text(verbatim: skill.summary).foregroundStyle(.secondary).font(.subheadline)
                            }.padding(.vertical, 5)
                        }
                    }
                }
            }
            Section("What to know") {
                Text(verbatim: item.guide?.considerations ?? item.notice).font(.subheadline)
                if let url = item.guide?.link { Link("Read the author’s guide", destination: url) }
                if !item.isBundled, let url = URL(string: item.source) {
                    Link("View source", destination: url)
                    DisclosureGroup("Package version") {
                        Text(verbatim: item.target).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if status == .failed && !item.isBundled {
                let errors = Set((state.snapshot?.rows ?? []).filter(item.matchesRuntime)
                    .compactMap { $0["state"]["error"].string }).filter { !$0.isEmpty }.sorted()
                if !errors.isEmpty {
                    Section("What OpenCode reported") {
                        ForEach(errors, id: \.self) { text in
                            Text(verbatim: text).font(.subheadline).textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .ocForm()
        .navigationTitle(featureTitle == nil ? "Plugin details" : "Installation")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    .accessibilityIdentifier("plugin.refresh")
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .navigationBarBackButtonHidden(busy)
        .ocOnEscape(!busy) { dismiss() }
        // The page this opened from stops reading while it is covered.
        .task(id: busy || phase != .active ? nil : OCCatalogRead(
            scope: item.id, revision: catalogs?.revision(.plugins, in: directory, including: state.snapshot?.file.directory)
        )) {
            guard !busy, phase == .active else { return }
            await state.refresh(api, directory: directory)
        }
        .alert(featureTitle.map { "Uninstall \($0)?" } ?? "Remove \(item.title)?", isPresented: $confirmingRemoval) {
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("plugin.remove.cancel")
            Button(featureTitle == nil ? "Remove plugin" : "Uninstall feature", role: .destructive) {
                state.start(item, install: false, api: api, directory: directory)
            }
            .accessibilityIdentifier("plugin.remove.confirm")
        } message: {
            Text(Self.removalMessage)
        }
    }

    private func refresh() {
        if state.readIssue == nil { state.clearIssue() }
        Task { await state.refresh(api, directory: directory, force: true) }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .accessibilityIdentifier("plugin.issue")
            }
            if let change = state.change {
                progress(change.title)
            } else if state.readIssue != nil {
                Button("Check status", systemImage: "arrow.clockwise", action: refresh)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else if let status, status != .available {
                let canUpdate = state.snapshot?.canUpdate(item) == true
                let note = Self.updateNote(for: item, status: status, canUpdate: canUpdate)
                HStack(alignment: note == nil ? .center : .firstTextBaseline, spacing: 10) {
                    if pending && state.checking { ProgressView().controlSize(.small) }
                    if let note {
                        Text(verbatim: note)
                            .font(.subheadline)
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("plugin.whats-new")
                    } else {
                        Label(status.rawValue, systemImage: status == .installed ? "checkmark.circle.fill" : "info.circle")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(status == .installed ? palette.ok : status == .failed ? palette.warn : palette.muted)
                            .accessibilityLabel(status.rawValue)
                            .accessibilityIdentifier("plugin.status")
                    }
                    Spacer(minLength: 0)
                    if state.snapshot?.canRemove(item) == true {
                        Button(featureTitle == nil ? "Remove" : "Uninstall", role: .destructive) { confirmingRemoval = true }
                            .frame(minHeight: 44).accessibilityIdentifier("plugin.remove")
                    }
                }
                .frame(minHeight: 44)
                if canUpdate {
                    primaryAction(version == item.version ? "Update" : "Update to \(item.version)", id: "plugin.update") {
                        state.startUpdate(item, api: api, directory: directory)
                    }
                }
                if item.isCoordinator {
                    Text("Unbound can’t verify all Coordinator settings on this server, so it won’t change them.").font(.footnote)
                } else if status == .other {
                    Text("OpenCode manages this version through another configuration.").font(.footnote)
                }
            } else if status == .available, let snapshot = state.snapshot {
                if snapshot.canOffer(item) {
                    primaryAction("Install", id: "plugin.install") {
                        state.start(item, install: true, api: api, directory: directory)
                    }
                } else if let reason = snapshot.unavailableReason(for: item) {
                    Label(reason, systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("plugin.unavailable")
                }
            }
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 18).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func primaryAction(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).foregroundStyle(palette.primaryButtonForeground)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(palette.primaryButtonBackground, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(verbatim: text).font(.headline)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("plugin.progress")
    }
}
