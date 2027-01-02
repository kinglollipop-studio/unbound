import SwiftUI

extension OCModelGroup {
    /// The project's own models first, then everything else with favorites on top.
    static func forChat(_ models: [OCModelOption], used: [String], search: String,
                        favorites: Set<String>) -> (used: [OCModelOption], others: [OCModelOption]) {
        let found = sections(models, search: search, favorites: favorites).flatMap(\.options)
        let used = used.compactMap { key in found.first { $0.id == key } }
        let ids = Set(used.map(\.id))
        return (used, found.filter { !ids.contains($0.id) })
    }
}

/// The model list inside the + panel.
struct OCComposerModels: View {
    let panel: OCComposerPanel
    let models: [OCModelOption]
    let used: [String]
    let selected: OCModelReference?
    let projectModel: String?
    let efforts: [String: String]
    let profile: String
    let agents: [OCModelAgent]
    let agent: String?
    let loading: Bool
    let saving: Bool
    let error: String?
    let retry: () -> Void
    let retryTitle: LocalizedStringKey
    let selectAgent: (String) -> Void
    let resetEffort: (OCModelOption) -> Void
    let choose: (OCModelReference) -> Void
    var contextSize: (OCModelOption) -> Int? = { $0.limit?.window }
    var choicesPaused = false

    @Environment(\.duetPalette) private var palette
    @State private var search = ""
    @State private var favorites: Set<String> = []

    private var favoritesKey: String { OCModelGroup.favoritesKey(profile) }

    var body: some View {
        let groups = OCModelGroup.forChat(models, used: used, search: search, favorites: favorites)
        VStack(spacing: 8) {
            OCComposerHeader(title: "Model") { panel.page = .menu }
                .overlay(alignment: .trailing) {
                    if saving || loading { ProgressView().controlSize(.small).padding(.trailing, 14) }
                }
            TextField("Search models", text: $search)
                .textFieldStyle(.plain).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .submitLabel(.search)
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(palette.subtle, in: Capsule())
                .accessibilityIdentifier("models.search")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let error {
                        Text(verbatim: error).font(.footnote).foregroundStyle(palette.warn)
                        Button(retryTitle, action: retry).buttonStyle(.bordered).accessibilityIdentifier("models.refresh")
                    }
                    if search.isEmpty, !agents.isEmpty { agentMenu }
                    section("Used in this project", groups.used, inProject: true)
                    section("All models", groups.others, inProject: false)
                    if groups.used.isEmpty, groups.others.isEmpty, !loading, error == nil {
                        Text(search.isEmpty ? "No models available" : "No matching models").foregroundStyle(palette.muted)
                    }
                }
                .padding(.bottom, 12)
                .disabled(saving)
            }
            .scrollDismissesKeyboard(.immediately)
            .accessibilityIdentifier("models.list")
        }
        .padding([.horizontal, .top], 12)
        .foregroundStyle(palette.ink)
        .task(id: favoritesKey) { favorites = Set(UserDefaults.ocProfile(profile).stringArray(forKey: favoritesKey) ?? []) }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ options: [OCModelOption], inProject: Bool) -> some View {
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
                    .padding(.leading, 6).accessibilityAddTraits(.isHeader)
                LazyVStack(spacing: 0) {
                    ForEach(options) { option in
                        if option.id != options.first?.id { Divider().padding(.horizontal, 14) }
                        row(option, detail: inProject ? remembered(option) : provider(option))
                    }
                }
                .background(palette.subtle, in: .rect(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func row(_ option: OCModelOption, detail: String) -> some View {
        let inUse = option.id == selected?.key
        let favorite = favorites.contains(option.id)
        return Button { choose(reference(option)) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: option.name).fontWeight(.medium)
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if favorite {
                    Image(systemName: "star.fill").font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityLabel("Favorite")
                }
                if inUse { Image(systemName: "checkmark").fontWeight(.semibold).accessibilityHidden(true) }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(choicesPaused)
        .accessibilityAddTraits(inUse ? .isSelected : [])
        .accessibilityIdentifier("models.select." + option.id)
        .contextMenu {
            Button(favorite ? "Remove from favorites" : "Favorite", systemImage: favorite ? "star.slash" : "star") {
                favorites.formSymmetricDifference([option.id])
                UserDefaults.ocProfile(profile).set(favorites.sorted(), forKey: favoritesKey)
            }
            if reference(option).variant != nil {
                Button("Default effort", systemImage: "arrow.uturn.backward") { resetEffort(option) }
                    .disabled(choicesPaused)
            }
        }
    }

    /// The model in use keeps the effort it runs with.
    private func reference(_ option: OCModelOption) -> OCModelReference {
        if let selected, option.allows(selected) { return selected }
        return option.remembering(efforts)
    }

    private func remembered(_ option: OCModelOption) -> String {
        let choices = [reference(option).variant.map(OCEffort.title), contextSize(option).map(OCContextWindow.short)]
            .compactMap { $0 }.joined(separator: ", ")
        let own = option.id == projectModel ? String(localized: "Project’s model") : ""
        return [choices, own].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func provider(_ option: OCModelOption) -> String { OCProviderName.title(option.reference.providerID) }

    private var agentMenu: some View {
        Menu {
            ForEach(agents) { item in
                Button { selectAgent(item.id) } label: {
                    if item.id == agent { Label(item.displayTitle, systemImage: "checkmark") } else { Text(verbatim: item.displayTitle) }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text("Agent")
                Spacer(minLength: 0)
                Text(verbatim: agent.map { OCModelAgent.displayTitle(for: $0, in: agents) } ?? "").foregroundStyle(palette.muted)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
            }
            .padding(.horizontal, 14).frame(minHeight: 46).contentShape(Rectangle())
            .background(palette.subtle, in: .rect(cornerRadius: 18, style: .continuous))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(choicesPaused)
        .accessibilityIdentifier("models.agent")
    }
}
