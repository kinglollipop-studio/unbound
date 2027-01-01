import Foundation
import SwiftUI

struct OCCommands: View {
    private enum Kind: Sendable {
        case command, skill, agent
        /// OpenCode writes these for its own terminal. Say the same thing plainly.
        func plain(_ text: String) -> String {
            guard self == .command else { return text }
            if text.hasPrefix("guided AGENTS.md setup") { return "Write the instructions for this project" }
            if text.hasPrefix("review changes [") { return "Review your changes, a commit, a branch or a pull request" }
            if text.contains("[pause/resume/clear]") { return "Set a goal to work toward. Add pause, resume or clear to change it" }
            return text
        }
        /// Unbound's own skills describe themselves to a model. These lines are for the owner.
        static func own(_ id: String) -> String? {
            switch id {
            case "unbound.make": "Make a page, report, dashboard or slide deck that opens in Unbound"
            case "unbound.draw": "Show a chart, drawing or small interactive piece in a reply"
            case "unbound.animate": "Make an animated video without a video model"
            case "unbound.chrome-bridge": "Work in the Chrome tabs you share from your Mac"
            case "unbound.proactive-workflows": "Check on this project and suggest what to do next"
            case "nano-coding": "Write short, simple code"
            case "nano-code2video": "Make a video with code"
            default: nil
            }
        }
        /// "make-artifacts" reads "Make artifacts".
        static func words(_ name: String) -> String {
            guard name.contains("-"), !name.contains(where: { $0.isWhitespace || $0.isUppercase || $0 == ":" }) else { return name }
            let text = name.replacingOccurrences(of: "-", with: " ")
            return text.prefix(1).uppercased() + text.dropFirst()
        }
        var endpoint: (path: String, key: String) {
            switch self {
            case .command: ("/api/command", "commands")
            case .skill: ("/api/skill", "skills")
            case .agent: ("/api/agent", "agents")
            }
        }
        var label: String {
            switch self {
            case .command: "Command"
            case .skill: "Skill"
            case .agent: "Agent"
            }
        }
    }

    private enum Category: String, CaseIterable, Identifiable, Sendable {
        case all, commands, skills, agents
        var id: Self { self }
        var title: String {
            switch self {
            case .all: "All"
            case .commands: "Commands"
            case .skills: "Skills"
            case .agents: "Agents"
            }
        }
    }

    private struct Entry: Identifiable, Hashable, Sendable {
        let id: String
        let kind: Kind
        let title, insertText: String
        let subtitle: String?

        /// A skill's description tells the model when to load it. Its first sentence says what it does.
        var summary: String? {
            guard kind == .skill, let subtitle, let end = subtitle.range(of: ". ") else { return subtitle }
            return String(subtitle[..<end.lowerBound])
        }
    }

    private struct Scope: Equatable, Sendable { let id: UUID; let directory: String }
    private struct LoadKey: Equatable, Sendable { let scope: Scope; let reloadToken: Int }

    let api: OCAPI
    let directory: String
    let canInsertAgent: Bool
    let onInsert: (String) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var filterText = ""
    @State private var selectedCategory: Category = .all
    @State private var detailEntry: Entry?
    @State private var pendingInsert: String?
    @State private var commands: [Entry] = []
    @State private var skills: [Entry] = []
    @State private var agents: [Entry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var reloadToken = 0
    @State private var loadedScope: Scope?
    @State private var activeLoadID: UUID?

    #if os(iOS)
    private let actionMinSize: CGFloat = 44
    #else
    private let actionMinSize: CGFloat = 28
    #endif

    init(api: OCAPI, directory: String, canInsertAgent: Bool, onInsert: @escaping (String) -> Void) {
        self.api = api
        self.directory = directory
        self.canInsertAgent = canInsertAgent
        self.onInsert = onInsert
    }

    private static let agentInsertionIssue = String(localized: "This command can’t use agents.")
    private var trimmedFilter: String { filterText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filteredCommands: [Entry] { filter(commands) }
    private var filteredSkills: [Entry] { filter(skills) }
    private var filteredAgents: [Entry] { filter(agents) }
    private var hasEntries: Bool { !commands.isEmpty || !skills.isEmpty || !agents.isEmpty }
    private var hasVisibleMatches: Bool { count(for: selectedCategory) > 0 }

    private func count(for category: Category) -> Int {
        switch category {
        case .all: filteredCommands.count + filteredSkills.count + filteredAgents.count
        case .commands: filteredCommands.count
        case .skills: filteredSkills.count
        case .agents: filteredAgents.count
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            palette.border.frame(height: 1)
            if let errorMessage, hasEntries {
                errorBanner(errorMessage)
                palette.border.frame(height: 1)
            }
            content
        }
        .background(palette.background)
        .task(id: OCCatalogRead(
            scope: LoadKey(scope: Scope(id: api.scopeID, directory: directory), reloadToken: reloadToken),
            revision: catalogs?.revision(.commands, in: directory)
        )) {
            await load()
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            if oldPhase != .active, newPhase == .active { requestRefresh() }
        }
        .sheet(item: $detailEntry, onDismiss: {
            guard let text = pendingInsert else { return }
            pendingInsert = nil
            onInsert(text)
        }) { detailSheet($0) }
    }

    private var filterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.faint).accessibilityHidden(true)
                    TextField("Filter", text: $filterText)
                        .textFieldStyle(.plain)
                        .foregroundStyle(palette.ink)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityLabel("Filter commands, skills, and agents")
                    if !filterText.isEmpty {
                        Button { filterText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(palette.muted)
                                .frame(minWidth: actionMinSize, minHeight: actionMinSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear filter")
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, filterText.isEmpty ? 10 : 0)
                .frame(minHeight: actionMinSize)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

                Button { requestRefresh() } label: {
                    Group {
                        if isLoading && hasEntries { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise").foregroundStyle(palette.muted) }
                    }
                    .frame(minWidth: actionMinSize, minHeight: actionMinSize)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 12)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Category.allCases) { categoryPill($0) }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func categoryPill(_ category: Category) -> some View {
        let isSelected = selectedCategory == category
        let itemCount = count(for: category)
        return Button { selectedCategory = category } label: {
            HStack(spacing: 5) {
                Text(category.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .fixedSize(horizontal: true, vertical: false)
                if hasEntries {
                    Text("\(itemCount)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .opacity(0.7)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .foregroundStyle(isSelected ? palette.background : palette.muted)
            .background(isSelected ? palette.ink : .clear, in: Capsule())
            .frame(minHeight: actionMinSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasEntries ? "\(category.title), \(itemCount)" : category.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warn).accessibilityHidden(true)
            Text(message).font(.caption).foregroundStyle(palette.muted).frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry") { requestRefresh() }
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentInk)
                .padding(.horizontal, 10)
                .frame(minHeight: actionMinSize)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .disabled(isLoading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(palette.subtle)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && !hasEntries {
            VStack(spacing: 8) {
                ProgressView()
                Text("Loading").font(.caption).foregroundStyle(palette.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if let errorMessage, !hasEntries {
            ContentUnavailableView {
                Label("Unable to load", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                actionButton("Retry") { requestRefresh() }
            }
        } else if !hasEntries {
            ContentUnavailableView {
                Label("Nothing available", systemImage: "tray")
            } actions: {
                actionButton("Refresh") { requestRefresh() }
            }
        } else if !hasVisibleMatches {
            ContentUnavailableView {
                Label(
                    trimmedFilter.isEmpty ? "No \(selectedCategory.title.lowercased())" : "No matches",
                    systemImage: trimmedFilter.isEmpty ? "tray" : "magnifyingglass"
                )
            } actions: {
                if !trimmedFilter.isEmpty { actionButton("Clear filter") { filterText = "" } }
                if selectedCategory != .all { actionButton("Show all") { selectedCategory = .all } }
            }
        } else {
            List {
                if selectedCategory == .all || selectedCategory == .commands { groupSection("Commands", entries: filteredCommands) }
                if selectedCategory == .all || selectedCategory == .skills { groupSection("Skills", entries: filteredSkills) }
                if selectedCategory == .all || selectedCategory == .agents { groupSection("Agents", entries: filteredAgents) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.background)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func actionButton(_ title: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: actionMinSize)
                .background(palette.subtle, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func groupSection(_ title: String, entries: [Entry]) -> some View {
        if !entries.isEmpty {
            Section {
                ForEach(entries) { entry in
                    row(entry)
                        .listRowBackground(palette.background)
                        .listRowSeparatorTint(palette.border)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 8))
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.footnote.weight(.semibold)).foregroundStyle(palette.faint)
                    if entries.first?.kind == .agent, !canInsertAgent {
                        Text(Self.agentInsertionIssue).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .textCase(nil)
            }
        }
    }

    private func canInsert(_ entry: Entry) -> Bool { entry.kind != .agent || canInsertAgent }

    private func row(_ entry: Entry) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Button { onInsert(entry.insertText) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.title).font(.subheadline.weight(.medium)).foregroundStyle(palette.ink)
                    if let summary = entry.summary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(palette.muted)
                            .lineLimit(entry.kind == .agent || !dynamicTypeSize.isAccessibilitySize ? 2 : nil)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: actionMinSize, alignment: .leading)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canInsert(entry))
            .opacity(canInsert(entry) ? 1 : 0.5)
            .accessibilityLabel([entry.title, entry.summary].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Inserts \(entry.insertText)")

            Button { detailEntry = entry } label: {
                Image(systemName: "info.circle")
                    .font(.body)
                    .foregroundStyle(palette.muted)
                    .frame(minWidth: actionMinSize, minHeight: actionMinSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Details for \(entry.title)")
            .accessibilityHint(canInsert(entry) ? "Review full details and insert" : "Review full details")
        }
    }

    private func detailSheet(_ entry: Entry) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    detailMeta(entry)
                    Text(verbatim: entry.title)
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button { detailEntry = nil } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.muted)
                        .frame(width: 30, height: 30)
                        .background(palette.subtle, in: Circle())
                        .frame(minWidth: actionMinSize, minHeight: actionMinSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close details")
                .ocCancelKey { detailEntry = nil }
            }
            .padding(16)

            palette.border.frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Description").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                        Text(entry.subtitle ?? "No description provided.")
                            .font(.body)
                            .foregroundStyle(entry.subtitle == nil ? palette.muted : palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Text it adds").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                        Text(entry.insertText)
                            .font(.callout.monospaced())
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }

            palette.border.frame(height: 1)

            if !canInsert(entry) {
                Text(Self.agentInsertionIssue)
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
            Button {
                pendingInsert = entry.insertText
                detailEntry = nil
            } label: {
                Text("Insert")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryButtonForeground)
                    .frame(maxWidth: .infinity, minHeight: max(actionMinSize, 34))
                    .background(palette.primaryButtonBackground, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canInsert(entry))
            .opacity(canInsert(entry) ? 1 : 0.5)
            .padding(16)
            .accessibilityHint("Inserts \(entry.insertText)")
        }
        .background(palette.background)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 320, idealWidth: 380, maxWidth: 440, minHeight: 260, maxHeight: 480)
        #endif
    }

    private func detailMeta(_ entry: Entry) -> some View {
        Text(entry.kind.label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.accentInk)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.accentSoft, in: Capsule())
    }

    private func filter(_ entries: [Entry]) -> [Entry] {
        guard !trimmedFilter.isEmpty else { return entries }
        return entries.filter {
            $0.title.localizedCaseInsensitiveContains(trimmedFilter)
                || $0.insertText.localizedCaseInsensitiveContains(trimmedFilter)
                || ($0.subtitle?.localizedCaseInsensitiveContains(trimmedFilter) ?? false)
        }
    }

    private func requestRefresh() {
        guard !isLoading else { return }
        isLoading = true
        reloadToken += 1
    }

    private func load() async {
        let scope = Scope(id: api.scopeID, directory: directory)
        if loadedScope != scope {
            commands = []
            skills = []
            agents = []
            pendingInsert = nil
            detailEntry = nil
        }
        let loadID = UUID()
        activeLoadID = loadID
        isLoading = true
        errorMessage = nil
        defer {
            if activeLoadID == loadID { activeLoadID = nil; isLoading = false }
        }
        let client = api
        let query = directory.isEmpty ? [:] : OCAPI.location(directory)
        async let c = Self.loadList(client, kind: .command, query: query)
        async let s = Self.loadList(client, kind: .skill, query: query)
        async let a = Self.loadList(client, kind: .agent, query: query)
        guard let (nextCommands, cErr) = await c,
              let (nextSkills, sErr) = await s,
              let (nextAgents, aErr) = await a,
              !Task.isCancelled, activeLoadID == loadID else { return }
        if cErr == nil { commands = nextCommands }
        if sErr == nil { skills = nextSkills }
        if aErr == nil { agents = nextAgents }
        loadedScope = scope
        errorMessage = [cErr, sErr, aErr].compactMap { $0 }.first
    }

    private nonisolated static func loadList(_ api: OCAPI, kind: Kind, query: [String: String]) async -> ([Entry], String?)? {
        do { return (parse(try await api.get(kind.endpoint.path, query: query), kind: kind), nil) }
        catch { return (error is CancellationError || (error as? URLError)?.code == .cancelled) ? nil : ([], error.localizedDescription) }
    }

    private nonisolated static func unwrapList(_ value: OCValue, key: String) -> [OCValue] {
        if case .array(let items) = value { return items }
        for candidate in ["data", key, "items", "value", "result"] {
            if case .array(let items) = value[candidate] { return items }
        }
        if case .object(let map) = value {
            let arrays = map.values.compactMap { if case .array(let list) = $0 { list } else { nil } }
            if arrays.count == 1, let only = arrays.first { return only }
        }
        return []
    }

    private nonisolated static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private nonisolated static func parse(_ value: OCValue, kind: Kind) -> [Entry] {
        let entries: [Entry] = unwrapList(value, key: kind.endpoint.key).compactMap { item in
            let desc = cleaned(item["description"].string)
            switch kind {
            case .command:
                guard let raw = cleaned(item["name"].string) else { return nil }
                let name = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
                guard !name.isEmpty else { return nil }
                return Entry(id: "command:\(name)", kind: .command, title: "/\(name)", insertText: "/\(name)", subtitle: desc.map(kind.plain))
            case .skill:
                guard let id = cleaned(item["id"].string) else { return nil }
                let name = cleaned(item["name"].string) ?? id
                return Entry(id: "skill:\(id)", kind: .skill, title: Kind.words(name), insertText: "/skills \(id)",
                             subtitle: Kind.own(id) ?? desc)
            case .agent:
                guard item["hidden"].bool != true, item["mode"].string != "primary",
                      let id = item["id"].string, !id.isEmpty else { return nil }
                let title = OCModelAgent.displayTitle(for: id, name: item["name"].string)
                return Entry(id: "agent:\(id)", kind: .agent, title: title, insertText: "@\(id) ", subtitle: item["description"].string)
            }
        }
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}
