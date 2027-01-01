import SwiftUI

/// What the + button of the message box opens, and what it knows about this chat's model.
/// `OCSessionModelPicker` presents it, fills in the model and saves what is chosen here.
@MainActor @Observable
final class OCComposerPanel {
    enum Page { case menu, models, amount }

    struct Model: Equatable {
        var name = ""
        var key: String?
        var effort: String?
        var efforts: [String] = []
        /// The context window OpenCode uses in this chat.
        var window: Int?
        var ready = false
        var problem: String?
    }

    enum Choice: Equatable {
        /// Nil follows the main settings even when the project already uses the same amount.
        case window(model: String, tokens: Int?, repairing: Bool = false)

        fileprivate func replaces(_ other: Self) -> Bool {
            switch (self, other) {
            case (.window(let a, _, _), .window(let b, _, _)): a == b
            }
        }
    }

    enum Action { case photos, files, commands, catchUp, projectFiles, terminal }

    var open = false { didSet { if open, !oldValue { page = .menu } } }
    var page = Page.menu {
        didSet {
            guard page != oldValue else { return }
            pageID = UUID()
            amountChoice = nil
            amountProblem = nil
        }
    }
    private(set) var pageID = UUID()
    private(set) var amountChoice: Choice?
    private(set) var amountProblem: String?
    var model = Model()
    /// Where this project's amount is kept. Nil while it loads, and in a task that can't read the project's settings.
    var window: OCContextWindow?
    var chatSize: Int?
    /// Chosen and not being saved yet, oldest first.
    private(set) var wanted: [Choice] = []
    var saving: Choice?

    /// A later choice of the same kind takes the place of one that still waits.
    func want(_ choice: Choice) {
        wanted.removeAll { choice.replaces($0) }
        wanted.append(choice)
    }

    func windowChoice(_ tokens: Int, model: String) -> Choice {
        guard let window, window.model.key == model else { return .window(model: model, tokens: tokens) }
        let amount: Int? = tokens == window.full ? nil : tokens
        let repairing: Bool
        if case .window(let key, let inFlight, _)? = saving, key == model {
            repairing = inFlight == amount
        } else {
            repairing = window.matches(amount, in: window.configured)
        }
        return .window(model: model, tokens: amount, repairing: repairing)
    }

    func saveAmount(_ tokens: Int, model: String) {
        guard page == .amount, amountChoice == nil else { return }
        let choice = Choice.window(model: model, tokens: tokens)
        amountProblem = nil
        amountChoice = choice
        want(choice)
    }

    func finishAmount(from pageID: UUID, problem: String? = nil) {
        guard self.pageID == pageID, amountChoice != nil else { return }
        amountChoice = nil
        amountProblem = problem
        if problem == nil { page = .menu }
    }

    func finishModelChoice(from pageID: UUID?) {
        if let pageID, page == .models, self.pageID == pageID { page = .menu }
    }

    /// Another chat took this one's place.
    func reset() {
        wanted = []
        saving = nil
        pageID = UUID()
        amountChoice = nil
        amountProblem = nil
        window = nil
        chatSize = nil
    }

    func nextWanted() -> Choice? { wanted.isEmpty ? nil : wanted.removeFirst() }

    var tokens: Int? {
        guard case .window(_, let tokens, _)? = chosenWindow else { return model.window }
        return tokens ?? window?.full
    }

    func isWindowSelected(_ tokens: Int) -> Bool {
        guard tokens == self.tokens else { return false }
        guard tokens == window?.full else { return true }
        if case .window(_, let amount, _)? = chosenWindow { return amount == nil }
        return window?.isSet == false
    }

    private var chosenWindow: Choice? {
        chosen.first { choice in
            switch choice {
            case .window(let key, _, _): key == model.key
            }
        }
    }

    private var chosen: [Choice] { wanted.reversed() + [saving].compactMap { $0 } }

    /// The chat holds more than fits, so OpenCode shortens it before the next reply.
    var oversize: Int? {
        guard let chatSize, let tokens, let limit = window?.shortensAt(tokens), chatSize > limit else { return nil }
        return chatSize
    }
}

/// What the chat adds to the panel.
struct OCComposerMenu {
    var canAttach = true
    /// Nil where there is nothing to catch up on.
    var canCatchUp: Bool?
    var canOpenTerminal = true
    var scheme: ColorScheme?
    var act: (OCComposerPanel.Action) -> Void = { _ in }
    var closed: () -> Void = {}
}

struct OCComposerPanelView: View {
    let panel: OCComposerPanel
    let menu: OCComposerMenu
    let chooseEffort: (String, String) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @State private var height: CGFloat = 320

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                tiles
                card
                if let problem = panel.model.problem {
                    note(Text(verbatim: problem))
                } else if let size = panel.oversize {
                    note(Text("This chat is at \(OCContextWindow.short(size)). Its older part is summarized before the next reply."))
                        .accessibilityIdentifier("composer.context.note")
                }
            }
            .padding(12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealWidth: type.isAccessibilitySize ? 380 : 340, idealHeight: height, maxHeight: height)
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add and options")
        .accessibilityIdentifier("composer.panel")
    }

    private func note(_ text: Text) -> some View {
        text.font(.footnote).foregroundStyle(palette.warn)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
    }

    private var tiles: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: type.isAccessibilitySize ? 1 : 3)
        return LazyVGrid(columns: columns, spacing: 8) {
            tile("Photos", "photo", id: "conversation.photos", .photos).disabled(!menu.canAttach)
            tile("Files", "paperclip", id: "conversation.attach", .files).disabled(!menu.canAttach)
            tile("Commands", "command", id: "conversation.commands", .commands)
            if let canCatchUp = menu.canCatchUp {
                tile("Catch me up", "text.line.first.and.arrowtriangle.forward", id: "conversation.catchUp", .catchUp)
                    .disabled(!canCatchUp)
            }
            tile("Project files", "folder", id: "conversation.files", .projectFiles)
            tile("Terminal", "terminal", id: "conversation.terminal", .terminal).disabled(!menu.canOpenTerminal)
        }
    }

    private func tile(_ title: LocalizedStringKey, _ symbol: String, id: String, _ action: OCComposerPanel.Action) -> some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 5))
        return Button { menu.act(action) } label: {
            layout {
                Image(systemName: symbol).font(.body).accessibilityHidden(true)
                Text(title).font(.footnote).lineLimit(type.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
                if type.isAccessibilitySize { Spacer(minLength: 0) }
            }
            .padding(.horizontal, type.isAccessibilitySize ? 14 : 4).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(palette.subtle, in: .rect(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
    }

    private var card: some View {
        VStack(spacing: 0) {
            modelRow
            if !panel.model.efforts.isEmpty {
                line
                // Read now: the chat can have another model by the time a level is saved.
                let key = panel.model.key
                OCEffortSlider(names: OCEffort.ordered(panel.model.efforts), chosen: panel.model.effort) { name in
                    if let key { chooseEffort(key, name) }
                }
                .id(panel.model.key)
                .disabled(!panel.model.ready)
            }
            if panel.tokens != nil || panel.window != nil {
                line
                contextRow
            }
        }
        .background(palette.subtle, in: .rect(cornerRadius: 18, style: .continuous))
    }

    private var line: some View { Divider().padding(.horizontal, 14) }

    private var modelRow: some View {
        Button { panel.page = .models } label: {
            HStack(spacing: 10) {
                if panel.model.ready {
                    Text(verbatim: panel.model.name).fontWeight(.semibold)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Model").fontWeight(.semibold)
                    if panel.model.problem == nil { ProgressView().controlSize(.small) }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                    .accessibilityHidden(true)
            }
            .modifier(OCComposerRow())
        }
        .accessibilityLabel(Text("Model, \(panel.model.name)"))
        .accessibilityHint("Choose the model or agent for this conversation.")
        .accessibilityIdentifier("conversation.model.choose")
    }

    @ViewBuilder private var contextRow: some View {
        let value = panel.tokens.map(OCContextWindow.short) ?? String(localized: "Default")
        if let window = panel.window, window.model.key == panel.model.key {
            Menu {
                ForEach(window.amounts, id: \.self) { tokens in
                    let title = window.amountTitle(tokens)
                    Button { panel.want(panel.windowChoice(tokens, model: window.model.key)) } label: {
                        if panel.isWindowSelected(tokens) { Label(title, systemImage: "checkmark") }
                        else { Text(verbatim: title) }
                        if tokens == window.full {
                            Text(window.mainIsSet ? "Same as main Settings" : "All this model has")
                        }
                    }
                    .accessibilityIdentifier("composer.context.\(tokens)")
                }
                if window.full == nil, window.canReset {
                    Button("Same as main Settings") {
                        panel.want(.window(model: window.model.key, tokens: nil, repairing: !window.isSet))
                    }
                }
                Divider()
                Button("Other amount…") { panel.page = .amount }.accessibilityIdentifier("composer.context.other")
            } label: {
                contextLabel(value, opens: true)
            }
            .menuIndicator(.hidden).menuStyle(.button).buttonStyle(.plain)
            .disabled(!panel.model.ready)
            .accessibilityLabel("Context").accessibilityValue(value)
            .accessibilityIdentifier("composer.context")
        } else {
            contextLabel(value, opens: false)
                .accessibilityElement(children: .combine).accessibilityIdentifier("composer.context")
        }
    }

    private func contextLabel(_ value: String, opens: Bool) -> some View {
        HStack(spacing: 10) {
            Text("Context")
            Spacer(minLength: 0)
            Text(verbatim: value).monospacedDigit().foregroundStyle(palette.muted)
            if opens {
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                    .accessibilityHidden(true)
            }
        }
        .modifier(OCComposerRow())
    }
}

/// One stop for each level. It follows the thumb at once and saves when the thumb is let go.
private struct OCEffortSlider: View {
    let names: [String]
    let chosen: String?
    let choose: (String) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var phase
    @State private var moved: Int?
    @State private var dragging = false

    private struct Pause: Equatable { let moved: Int?, dragging: Bool }

    private var rest: Int {
        chosen.flatMap { names.firstIndex(of: $0) } ?? names.firstIndex(of: "medium") ?? (names.count - 1) / 2
    }
    private var value: String {
        if let moved, names.indices.contains(moved) { return OCEffort.title(names[moved]) }
        return chosen.map(OCEffort.title) ?? String(localized: "Default")
    }

    var body: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        Group {
            if names.count > 1 {
                layout {
                    Text("Effort").accessibilityHidden(true)
                    Slider(value: Binding { Double(moved ?? rest) } set: { moved = Int($0.rounded()) },
                           in: 0...Double(names.count - 1), step: 1) {
                        Text("Effort")
                    } onEditingChanged: { editing in
                        dragging = editing
                        if !editing { save() }
                    }
                    .labelsHidden()
                    .tint(palette.primaryButtonBackground)
                    .accessibilityValue(value)
                    .accessibilityIdentifier("composer.effort")
                    shownValue
                }
                .modifier(OCComposerRow())
            } else {
                Button { choose(names[0]) } label: {
                    layout {
                        Text("Effort")
                        Spacer(minLength: 0)
                        shownValue
                    }
                    .modifier(OCComposerRow())
                }
                .accessibilityLabel("Effort").accessibilityValue(value)
                .accessibilityIdentifier("composer.effort")
            }
        }
        // The keyboard and VoiceOver move the thumb without a drag, one step at a time.
        .task(id: Pause(moved: moved, dragging: dragging)) {
            guard moved != nil, !dragging, (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            save()
        }
        // Another model's levels can arrive while the thumb is held.
        .onChange(of: names) { moved = nil }
        .onChange(of: phase) { _, phase in if phase != .active, moved != nil { save() } }
        .onDisappear { if moved != nil { save() } }
    }

    /// As wide as the longest name, so the slider keeps its length.
    private var shownValue: some View {
        ZStack(alignment: .trailing) {
            ForEach(names, id: \.self) { Text(verbatim: OCEffort.title($0)).hidden() }
            Text("Default").hidden()
            Text(verbatim: value).foregroundStyle(palette.muted)
        }
        .fixedSize().accessibilityHidden(names.count > 1)
    }

    private func save() {
        defer { moved = nil }
        let level = moved ?? rest
        guard names.indices.contains(level) else { return }
        let name = names[level]
        if name != chosen { choose(name) }
    }
}

/// The amount as a number, for what the menu doesn't offer.
struct OCComposerAmount: View {
    let panel: OCComposerPanel
    @Environment(\.duetPalette) private var palette
    /// The model this page was opened for.
    @State private var model: String?
    @State private var text = ""
    @FocusState private var editing: Bool
    private var tokens: Int? { OCContextWindow.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            OCComposerHeader(title: "Context") { panel.page = .menu }
            TextField("Tokens", text: $text, prompt: Text(verbatim: "128K").foregroundStyle(palette.muted))
                .monospacedDigit().autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters).keyboardType(.numbersAndPunctuation)
                #endif
                .focused($editing).onSubmit(save)
                .ocField(needsAttention: !text.isEmpty && tokens == nil)
                .disabled(panel.amountChoice != nil)
                .accessibilityIdentifier("context.amount")
            if let problem = panel.amountProblem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("From 16,000 to 10 million tokens, such as 128000 or 128K. Messages above the model’s own limit fail.")
                .font(.footnote).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
            Button("Save", action: save).ocProminent().disabled(tokens == nil || panel.amountChoice != nil)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("context.save")
        }
        .padding(12)
        .frame(idealWidth: 340)
        .foregroundStyle(palette.ink)
        .onAppear {
            model = panel.model.key
            editing = true
        }
    }

    private func save() {
        guard let tokens, let model else { return }
        panel.saveAmount(tokens, model: model)
    }
}

struct OCComposerHeader: View {
    let title: LocalizedStringKey
    let back: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: back) {
                Image(systemName: "chevron.left").fontWeight(.semibold)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Back").accessibilityIdentifier("composer.back")
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
    }
}

private struct OCComposerRow: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 14).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle())
    }
}
