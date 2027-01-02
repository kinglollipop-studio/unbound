import SwiftUI

/// Favorites only change the ordering of the models OpenCode currently offers.
/// They never supply a selection, route, credential or unavailable entry.
struct OCModelGroup: Identifiable, Equatable {
    let provider: String?
    let options: [OCModelOption]
    var id: String { provider.map { "provider/" + $0 } ?? "favorites" }

    static func favoritesKey(_ profile: String) -> String { "unbound.modelFavorites." + profile }

    static func sections(_ models: [OCModelOption], search: String, favorites: Set<String>) -> [Self] {
        let words = search.split(whereSeparator: \.isWhitespace)
        var ids = Set<String>()
        let shown = models.filter { option in
            ids.insert(option.id).inserted && words.allSatisfy { word in
                option.name.localizedStandardContains(String(word)) || option.id.localizedStandardContains(String(word))
                    || option.providerName?.localizedStandardContains(String(word)) == true
                    || OCProviderName.title(option.reference.providerID).localizedStandardContains(String(word))
            }
        }
        let top = shown.filter { favorites.contains($0.id) }
        let others = Dictionary(grouping: shown.filter { !favorites.contains($0.id) }, by: { $0.reference.providerID })
        var groups = top.isEmpty ? [] : [Self(provider: nil, options: top)]
        groups += others.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Self(provider: $0, options: others[$0] ?? []) }
        return groups
    }
}

struct OCModelChoiceSheet: View {
    /// A page opened from another page, which already has a way back.
    var isPage = false
    let title: String
    let models: [OCModelOption]
    let selected: OCModelReference?
    let automaticTitle: String?
    let profile: String
    var nativeDefault: OCModelDefault?
    var showsDefault = true
    /// In a chat, Done applies an effort edited for the model already in use by default.
    var savesDefaultEffortOnDone = false
    /// Says which model new chats really use when it isn't simply the default.
    var defaultNote: String?
    var agents: [OCModelAgent] = []
    var agent: String?
    var selectAgent: ((String) -> Void)?
    var supportsEffort = false
    /// The effort last chosen for each model, by model.
    var efforts: [String: String] = [:]
    /// Saves an effort without picking its model. Without it, this page keeps the effort until its model is picked.
    var changeEffort: ((OCModelReference) -> Void)?
    /// Set where the owner can also change a model's context window.
    var windows: OCAPI?
    /// The project whose own window changes here, instead of the main settings.
    var windowsProject: String?
    /// Runs after a model's context window is saved from this page.
    var onWindowChange: (() -> Void)?
    /// A second choice without a model, for a fallback the owner can switch off.
    var offTitle: String?
    var isOff = false
    var turnOff: (() -> Void)?
    var loading = false
    var saving = false
    var savingChoice = false
    var choicesPaused = false
    var error: String?
    var refresh: (@MainActor @Sendable () async -> Void)?
    var retry: (() -> Void)?
    var refreshTitle: LocalizedStringKey = "Try again"
    var retryTitle: LocalizedStringKey = "Try again"
    var context: AnyView?
    let choose: (OCModelReference?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var heightClass
    private var short: Bool { heightClass == .compact && !textSize.isAccessibilitySize }
    #else
    private let short = false
    #endif
    @FocusState private var editingSearch: Bool
    @State private var search = ""
    @State private var windowOption: OCModelOption?
    @State private var favorites: Set<String> = []
    @State private var kept: [String: OCModelReference] = [:]
    @State private var reviewedDefaultEffort: OCModelReference?

    private var bookmarkKey: String { OCModelGroup.favoritesKey(profile) }
    private var windowRead: OCCatalogRead<UUID>? {
        guard let windows, catalogs?.reloading != true else { return nil }
        let global = catalogs?.contextWindows.globalDirectory
        return OCCatalogRead(scope: windows.scopeID, revision: catalogs?.revision(.models, in: windowsProject ?? "", including: global))
    }

    private func contextSize(_ option: OCModelOption) -> Int? {
        if let settings = catalogs?.contextWindows.settings(for: option, project: windowsProject) {
            return settings.limit?.window
        }
        return option.limit?.window
    }
    private var groups: [OCModelGroup] {
        OCModelGroup.sections(models, search:search, favorites:favorites)
    }
    private var filtering: Bool { !search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    private var unavailable: Bool {
        guard let selected else { return false }
        return !loading && error == nil && !models.contains { $0.allows(selected) }
    }

    var pullToRefresh: (@Sendable () async -> Void)? {
        guard let refresh else { return nil }
        return { await refresh() }
    }

    @ViewBuilder var body: some View {
        if isPage {
            content
        } else {
            NavigationStack { content }
                .interactiveDismissDisabled(saving)
                #if os(macOS)
                .frame(minWidth: 420, idealWidth: 530, minHeight: 400, idealHeight: 610)
                #else
                .presentationDetents([.large])
                #endif
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            searchField.padding(.horizontal, 16).padding(.vertical, short ? 4 : 10)
            if savingChoice {
                ProgressView("Saving choices…").font(.callout)
                    .frame(maxWidth: 720, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
            }
            let list = ScrollView {
                LazyVStack(alignment: .leading, spacing: short ? 9 : 16) {
                    if let error {
                        Label(error, systemImage:"exclamationmark.triangle")
                            .foregroundStyle(palette.warn).font(.callout)
                        if retry != nil || refresh != nil {
                            Button(retry == nil ? refreshTitle : retryTitle) {
                                if let retry { retry() }
                                else if let refresh { Task { await refresh() } }
                            }.buttonStyle(.bordered).disabled(loading || saving)
                                .accessibilityIdentifier("models.refresh")
                        }
                    }
                    if unavailable, !filtering, let selected {
                        Text("\(selected.title) or its selected effort is unavailable here.")
                            .font(.callout).foregroundStyle(palette.warn)
                    }
                    if !filtering {
                        if let context { context }
                        if short, showsDefault, automaticTitle == nil, let selectAgent, !agents.isEmpty {
                            HStack(spacing: 10) {
                                defaultSummary
                                agentMenu(selectAgent)
                            }
                        } else {
                            if showsDefault, automaticTitle == nil { defaultSummary }
                            if let selectAgent, !agents.isEmpty { agentMenu(selectAgent) }
                        }
                        if let automaticTitle {
                            plainChoice(automaticTitle, detail: automaticDetail, chosen: selected == nil && !isOff,
                                        id: "models.automatic") { complete(nil) }
                        }
                        if let offTitle, let turnOff {
                            plainChoice(offTitle, chosen: isOff, id: "models.off") {
                                dismiss()
                                turnOff()
                            }
                        }
                    }
                    if loading && models.isEmpty {
                        ProgressView("Loading OpenCode models…").frame(maxWidth:.infinity).padding()
                    } else if groups.isEmpty && error == nil {
                        ContentUnavailableView(filtering ? "No matching models" : "No models available",
                                               systemImage:filtering ? "magnifyingglass" : "cpu",
                                               description: Text(filtering ? "Try a different model or provider." :
                                                "Check the providers connected to this OpenCode server."))
                    }
                    ForEach(groups) { section in
                        providerSection(section)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 28)
                .disabled(saving)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("models.list")
            .scrollDismissesKeyboard(.immediately)
            if let pullToRefresh {
                list.refreshable(action: pullToRefresh)
            } else {
                list
            }
        }
        .foregroundStyle(palette.ink)
        .background(palette.background)
        .navigationTitle(title)
        .navigationDestination(item: $windowOption) { option in
            if let windows {
                OCContextWindowPage(api: windows, option: option, project: windowsProject) {
                    onWindowChange?()
                    windowOption = nil
                }
                .ocTracksSubpage()
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(short && editingSearch ? .hidden : .visible, for: .navigationBar)
        #endif
        .toolbar {
            if saving || (loading && !models.isEmpty) {
                ToolbarItem(placement: .automatic) { ProgressView().controlSize(.small) }
            }
            if !isPage {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: done).disabled(saving)
                        .accessibilityIdentifier("models.done")
                }
            }
        }
        .task(id: bookmarkKey) { favorites = Set(UserDefaults.standard.stringArray(forKey: bookmarkKey) ?? []) }
        .task(id: windowRead) { [windowRead] in
            if windowRead != nil, let windows {
                await catalogs?.contextWindows.refresh(using: OCModelClient(api: windows), project: windowsProject)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
            TextField("Model or provider", text:$search)
                .textFieldStyle(.plain).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .submitLabel(.search)
                .focused($editingSearch)
                .onSubmit { editingSearch = false }
                .accessibilityIdentifier("models.search")
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(palette.muted)
                        .frame(width: 36, height:44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            if short && editingSearch {
                Button { editingSearch = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide keyboard")
                .accessibilityIdentifier("models.keyboard.dismiss")
            }
        }
        .padding(.leading,14).padding(.trailing,8)
        .frame(minHeight:44)
        .background(palette.surface,in:Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth:0.75))
    }

    private func providerSection(_ group: OCModelGroup) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Label(group.provider.map { OCProviderName.title($0) } ?? "Favorites",
                  systemImage: group.provider.map(OCProviderName.symbol) ?? "star.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
                .padding(.leading,5)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(group.options) { option in
                    if option.id != group.options.first?.id { Divider().padding(.leading,14) }
                    modelRow(option, showProvider: group.provider == nil)
                }
            }
            .background(palette.surface, in:RoundedRectangle(cornerRadius:18,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:18,style:.continuous).strokeBorder(palette.border,lineWidth:0.7))
        }
    }

    private func caption(_ option: OCModelOption, showProvider: Bool) -> String? {
        let size = windows == nil ? nil : contextSize(option).map { String(localized: "\(OCContextWindow.short($0)) context") }
        let parts = [showProvider ? OCProviderName.title(option.reference.providerID) : nil, size].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func modelRow(_ option: OCModelOption, showProvider: Bool) -> some View {
        let selectedHere = option.id == selected?.key
        let isDefault = showsDefault && option.id == nativeDefault?.reference.key
        let variant = shown(option).variant
        let showEffort = supportsEffort && (!option.variants.isEmpty || variant != nil)
        // The chosen row always says its effort; the others only when one was chosen for them.
        let effort = variant?.capitalized ?? (selectedHere ? String(localized: "Default") : String(localized: "Effort"))
        let favorite = favorites.contains(option.id)
        return HStack(spacing:0) {
            Button {
                complete(selectedHere && selected.map(option.allows) != true ? preferred(option) : shown(option))
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim:option.name).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                        if let caption = caption(option, showProvider: showProvider) {
                            Text(verbatim: caption).font(.caption).foregroundStyle(palette.muted)
                        }
                        if isDefault { defaultBadge.accessibilityHidden(true) }
                    }
                    .fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength: 3)
                    if selectedHere {
                        Image(systemName:"checkmark").foregroundStyle(palette.accentInk)
                            .font(.callout.weight(.semibold))
                    }
                }
                .frame(minHeight:44)
                .padding(.vertical,7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(choicesPaused)
            .accessibilityIdentifier("models.select." + option.id)
            .accessibilityAddTraits(selectedHere ? .isSelected : [])
            .accessibilityValue(isDefault ? "OpenCode’s choice" : "")
            if showEffort || windows != nil {
                Menu {
                    // Not a Section: on iOS, its buttons lose their accessibility identifiers.
                    if showEffort {
                        Button {
                            setEffort(nil, of: option)
                        } label: {
                            if variant == nil { Label("Default effort",systemImage:"checkmark") }
                            else { Text("Default effort") }
                        }
                        .disabled(choicesPaused)
                        ForEach(option.variants,id:\.self) { choice in
                            Button { setEffort(choice, of: option) } label: {
                                if choice == variant { Label(choice.capitalized,systemImage:"checkmark") }
                                else { Text(verbatim:choice.capitalized) }
                            }
                            .disabled(choicesPaused)
                            .accessibilityIdentifier("models.variant." + choice)
                        }
                    }
                    if windows != nil {
                        if showEffort { Divider() }
                        Button { windowOption = option } label: {
                            Text("Context window…")
                            if let window = contextSize(option) { Text("\(OCContextWindow.short(window)) tokens") }
                        }
                        .accessibilityIdentifier("models.context." + option.id)
                    }
                } label: {
                    if showEffort {
                        HStack(spacing: 4) {
                            Text(verbatim: effort).font(.footnote.weight(selectedHere ? .semibold : .regular))
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(selectedHere ? palette.ink : palette.muted)
                        .padding(.horizontal, 10).frame(minHeight: 30)
                        .background(selectedHere ? palette.subtle : .clear, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    } else {
                        Image(systemName: "ellipsis").font(.callout).foregroundStyle(palette.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                }
                .menuIndicator(.hidden).menuStyle(.button).buttonStyle(.plain).fixedSize()
                .accessibilityLabel(showEffort ? "Choose effort for \(option.name)" : "Options for \(option.name)")
                .accessibilityValue(showEffort ? variant?.capitalized ?? "Default effort" : "")
                .accessibilityIdentifier("models.effort." + option.id)
            }
            Button {
                if favorite { favorites.remove(option.id) } else { favorites.insert(option.id) }
                UserDefaults.standard.set(favorites.sorted(), forKey:bookmarkKey)
            } label: {
                Image(systemName:favorite ? "star.fill" : "star").font(.callout)
                    .foregroundStyle(favorite ? palette.accentInk : palette.muted)
                    .frame(width:44,height:44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "Remove \(option.name) from favorites" : "Favorite \(option.name)")
            .accessibilityIdentifier("models.favorite." + option.id)
        }
        .padding(.leading,14).padding(.trailing,4)
    }

    private var defaultSummary: some View {
        let title = nativeDefault?.displayName
            ?? String(localized: loading ? "Loading model…" : "Unavailable")
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "cpu").foregroundStyle(palette.accentInk).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("OpenCode’s choice")
                    .font(.caption.weight(.semibold)).foregroundStyle(palette.accentInk)
                Text(verbatim: title).font(.body.weight(.semibold))
                if let defaultNote {
                    Text(verbatim: defaultNote).font(.footnote).foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, short ? 6 : 11)
        .duetCard(cornerRadius: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("OpenCode’s choice")
        .accessibilityValue(title)
        .accessibilityHint(Text(verbatim: defaultNote ?? ""))
        .accessibilityIdentifier("models.default")
    }

    private var defaultBadge: some View {
        Text("Default")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(palette.accentInk)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(palette.accentSoft, in: Capsule())
    }

    private func agentMenu(_ change: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(agents) { item in
                Button { change(item.id) } label: {
                    if item.id == agent { Label(item.displayTitle,systemImage:"checkmark") }
                    else { Text(verbatim:item.displayTitle) }
                }
            }
        } label: {
            HStack(spacing:10) {
                Label("Agent",systemImage:"person.crop.circle")
                Spacer(minLength:4)
                Text(verbatim: agent.map { OCModelAgent.displayTitle(for: $0, in: agents) } ?? "OpenCode’s choice")
                    .foregroundStyle(palette.muted)
                Image(systemName:"chevron.up.chevron.down").font(.footnote)
            }
            .padding(.horizontal,14).frame(minHeight:46).contentShape(Rectangle())
            .background(palette.surface, in:RoundedRectangle(cornerRadius:16))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityIdentifier("models.agent")
    }

    /// What following OpenCode means at the moment. Once a model is picked, OpenCode only reports that one.
    private var automaticDetail: String? {
        guard showsDefault, selected == nil, !isOff else { return nil }
        let detail = [nativeDefault?.displayName, defaultNote].compactMap { $0 }.joined(separator: ". ")
        return detail.isEmpty ? nil : detail
    }

    private func plainChoice(_ title: String, detail: String? = nil, chosen: Bool, id: String, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(verbatim: detail).font(.footnote).foregroundStyle(palette.muted)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if chosen { Image(systemName:"checkmark").foregroundStyle(palette.accentInk) }
            }.padding(.horizontal,14).padding(.vertical,detail == nil ? 0 : 9).frame(minHeight:46).contentShape(Rectangle())
                .background(palette.surface, in:RoundedRectangle(cornerRadius:16))
        }
        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(choicesPaused)
        .accessibilityIdentifier(id)
    }

    private func preferred(_ option: OCModelOption) -> OCModelReference {
        kept[option.id] ?? option.remembering(efforts)
    }

    /// What this row says and picks. The model in use always shows the effort it runs with.
    private func shown(_ option: OCModelOption) -> OCModelReference {
        if let selected, option.id == selected.key { return selected }
        if selected == nil, showsDefault, let standard = nativeDefault?.reference, option.id == standard.key {
            if savesDefaultEffortOnDone, reviewedDefaultEffort != standard { return standard }
            return kept[option.id] ?? standard
        }
        return preferred(option)
    }

    /// Changes only the effort. The page stays open and the picked model stays picked.
    private func setEffort(_ variant: String?, of option: OCModelOption) {
        let model = option.reference.withVariant(variant)
        guard model != shown(option) else { return }
        if let changeEffort { return changeEffort(model) }
        kept[option.id] = model
        if savesDefaultEffortOnDone, selected == nil, showsDefault,
           let standard = nativeDefault?.reference, standard.key == option.id {
            reviewedDefaultEffort = standard
        } else if reviewedDefaultEffort?.key == option.id {
            reviewedDefaultEffort = nil
        }
        if option.id == selected?.key { choose(model) }
    }

    private func done() {
        if let edited = effortOnDone(kept: kept, reviewedDefault: reviewedDefaultEffort) {
            complete(edited)
        } else {
            dismiss()
        }
    }

    func effortOnDone(kept: [String: OCModelReference], reviewedDefault: OCModelReference?) -> OCModelReference? {
        guard savesDefaultEffortOnDone, selected == nil, showsDefault,
              let standard = nativeDefault?.reference, reviewedDefault == standard,
              let edited = kept[standard.key], edited != standard else { return nil }
        return edited
    }

    private func complete(_ model: OCModelReference?) {
        // The session picker handles closing and reporting any save problem.
        if refresh == nil { dismiss() }
        choose(model)
    }
}
