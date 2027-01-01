import SwiftUI

/// One value on one row, with a control that fits it.
struct OCSettingRow: View {
    let place: OCSettingPlace
    let schema: OCValue
    /// There is no "same as before" for this one: the entry needs a value.
    var required = false
    let inherited: OCValue?
    @Binding var value: OCValue?
    /// Explains the row where the shared words don't.
    var about: String?
    @State private var replacingHidden = false
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var note: String? { about ?? OCSettingWords.note(place.name) }
    private var follows: String? { required ? nil : draft.followsTitle }
    private var shown: OCValue? { value ?? inherited }
    private var id: String { "native-setting." + place.path.joined(separator: ".") }

    var body: some View {
        if value == .null {
            OCHiddenRow(title: place.title) {
                replacingHidden = true
                value = draft.schema.start(schema)
            }
        } else {
            control.accessibilityIdentifier(id)
        }
    }

    @ViewBuilder private var control: some View {
        switch draft.schema.shape(schema) {
        case .flag where place.name == "disabled" || place.name == "hidden": inverted
        case .flag:
            menu([(.bool(true), String(localized: "On")), (.bool(false), String(localized: "Off"))])
        case .choice(let choices):
            menu(choices.map { (.string($0), OCSettingWords.choice($0, of: place.name)) })
        case .model: OCSettingModelRow(place: place, required: required, inherited: inherited, value: $value)
        case .number where OCSettingWords.isWait(place.name):
            OCSettingWaitRow(place: place, schema: schema, note: note, follows: follows, endless: false, inherited: inherited, value: $value)
        case .number: OCSettingNumberRow(place: place, schema: schema, note: note, required: required, inherited: inherited, value: $value)
        case .text(let suggestions): text(suggestions)
        case .texts where place.name == "extensions": OCSettingChipsRow(place: place, inherited: inherited, value: $value)
        case .texts: OCSettingLineRow(place: place, note: note, required: required, inherited: inherited, value: $value)
        case .oneOf(let branches): union(branches)
        default:
            OCSettingLink(place: place, schema: schema, inherited: inherited, value: $value, note: note)
        }
    }

    /// OpenCode stores the opposite of what the row asks.
    private var inverted: some View {
        Toggle(isOn: Binding(get: { shown?.bool != true }, set: { on in
            let off = !on
            if off == (inherited?.bool ?? false), !required { value = nil } else { value = .bool(off) }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).foregroundStyle(palette.ink)
                if let note { Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted) }
            }
        }
        .toggleStyle(.switch).tint(palette.accent)
        .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 50)
    }

    private var title: String {
        place.name == "disabled" && draft.project != nil && inherited != nil ? String(localized: "Use in this project") : place.title
    }

    private func menu(_ options: [(OCValue, String)]) -> some View {
        OCSettingMenuRow(title: place.title, note: note, options: options.map { .init(value: $0.0, title: $0.1) },
                         follows: follows, inherited: inherited, value: $value)
    }

    // MARK: Text

    static func hidesText(at path: [String], replacingHidden: Bool) -> Bool {
        replacingHidden || OCSettingsEdit.isSecret(at: path)
    }

    static func fileTypes(_ value: OCValue?, inherited: OCValue?) -> (words: [String], fromMain: Bool) {
        let words = (value ?? inherited)?.array.compactMap(\.string) ?? []
        return (words, value == nil && !words.isEmpty)
    }

    @ViewBuilder private func text(_ suggestions: [String]) -> some View {
        if place.name == "timezone" {
            NavigationLink { OCTimeZonePage(follows: draft.followsTitle, value: $value) } label: {
                OCSettingsLine(title: place.title, note: note, value: OCSettingIndex.value("timezone", shown))
            }
            .buttonStyle(.plain)
        } else if ["agent", "default_agent"].contains(place.name), let agents = draft.catalog?.agents, !agents.isEmpty {
            menu(known(agents.filter { place.name == "agent" || $0.isPrimaryChoice }.map { (.string($0.id), $0.displayTitle) }) {
                OCModelAgent.displayTitle(for: $0, in: agents)
            })
        } else if place.name == "provider", place.parent == "websearch" || place.path.first == "websearch", !draft.searchServices.isEmpty {
            menu(known(suggestions.map { (.string($0), OCSettingWords.choice($0, of: place.name)) }
                + draft.searchServices.sorted { $0.value < $1.value }.map { (.string($0.key), $0.value) }))
        } else {
            OCSettingTextRow(place: place, note: note, suggestions: suggestions, required: required, inherited: inherited,
                             value: $value, secret: Self.hidesText(at: place.path, replacingHidden: replacingHidden))
        }
    }

    /// A value that isn't offered any more stays visible instead of looking unset.
    private func known(_ options: [(OCValue, String)], title: (String) -> String = { $0 }) -> [(OCValue, String)] {
        guard let value, !options.contains(where: { $0.0 == value }) else { return options }
        return options + [(value, value.string.map(title) ?? "")]
    }

    // MARK: Several kinds in one place

    @ViewBuilder private func union(_ branches: [OCSettingBranch]) -> some View {
        let endless = branches.contains { $0.fixed == .bool(false) }
        if OCSettingWords.isWait(place.name) {
            OCSettingWaitRow(place: place, schema: schema, note: note, follows: follows, endless: endless, inherited: inherited, value: $value)
        } else if branches.allSatisfy({ $0.fixed != nil || draft.schema.shape($0.schema).isLeaf }) {
            let current = value.flatMap { draft.schema.branch(of: $0, in: branches) }
            OCSettingMenuRow(title: place.title, note: note,
                             options: branches.map { .init(value: .number(Decimal($0.id)), title: $0.title) },
                             follows: follows, inherited: inherited.flatMap { draft.schema.branch(of: $0, in: branches) }.map { .number(Decimal($0.id)) },
                             value: Binding(get: { current.map { .number(Decimal($0.id)) } }, set: { picked in
                                 draft.forget(below: place.path)
                                 guard let id = picked?.int, let branch = branches.first(where: { $0.id == id }) else { value = nil; return }
                                 value = branch.fixed ?? draft.schema.start(branch.schema)
                             }))
            if let current, current.fixed == nil {
                OCSettingRow(place: place, schema: current.schema, required: true, inherited: nil, value: $value, about: hint(current))
            }
        } else {
            OCSettingLink(place: place, schema: schema, inherited: inherited, value: $value, note: note)
        }
    }

    private func hint(_ branch: OCSettingBranch) -> String? {
        guard case .text = draft.schema.shape(branch.schema) else { return nil }
        if place.name == "buffer" { return String(localized: "A part of the context window, such as 20%") }
        return place.path.first == "experimental" ? String(localized: "Such as 60 minutes") : nil
    }
}

// MARK: Menus

struct OCSettingMenuRow: View {
    struct Option: Identifiable {
        let value: OCValue
        let title: String
        var id: String { (try? value.json()) ?? title }
    }

    let title: String
    let note: String?
    let options: [Option]
    /// Nil where the entry needs a value.
    let follows: String?
    let inherited: OCValue?
    @Binding var value: OCValue?

    private static let unknownID = "\0unknown"

    private var selection: Binding<String?> {
        Binding(get: {
            guard let value else { return nil }
            return options.first { $0.value == value }?.id ?? Self.unknownID
        }, set: { id in
            value = id.flatMap { id in options.first { $0.id == id }?.value }
        })
    }
    /// What following the main settings comes down to.
    private var followsNow: String? {
        guard let follows else { return nil }
        guard let main = options.first(where: { $0.value == inherited }) else { return follows }
        return "\(follows) (\(main.title))"
    }
    private var displayValue: String {
        if let match = options.first(where: { $0.value == value }) { return match.title }
        if let value { return value.string.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Choose") }
        return options.first { $0.value == inherited }?.title ?? follows ?? String(localized: "Choose")
    }

    var body: some View {
        Menu {
            Picker(title, selection: selection) {
                if let followsNow { Text(verbatim: followsNow).tag(String?.none) }
                ForEach(options) { Text(verbatim: $0.title).tag(String?.some($0.id)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            OCSettingsLine(title: title, note: note, value: displayValue, indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

struct OCSettingModelRow: View {
    let place: OCSettingPlace
    let required: Bool
    let inherited: OCValue?
    @Binding var value: OCValue?
    @Environment(OCSettingDraft.self) private var draft

    var body: some View {
        let picked = value.flatMap(OCModelReference.init(configured:))
        let main = inherited.flatMap(OCModelReference.init(configured:))
        NavigationLink {
            picker(using: draft).ocEscapeGoesBack()
        } label: {
            OCSettingsLine(title: place.title, value: (picked ?? main).map { draft.catalog?.displayName($0) ?? $0.title } ?? draft.followsTitle)
        }
        .buttonStyle(.plain)
    }

    func picker(using draft: OCSettingDraft) -> OCModelChoiceSheet {
        OCModelChoiceSheet(isPage: true, title: place.title, models: draft.catalog?.models ?? [],
                           selected: value.flatMap(OCModelReference.init(configured:)),
                           automaticTitle: required ? nil : draft.followsTitle, profile: draft.api.baseURL.absoluteString,
                           showsDefault: false, supportsEffort: true, loading: draft.loadingCatalog,
                           error: draft.catalogIssue, refresh: { await draft.readChoices() }) { choice in
            value = choice?.configured(preserving: value ?? .null)
        }
    }
}

/// Waits come in familiar steps, with room for any other number of seconds.
private struct OCSettingWaitRow: View {
    let place: OCSettingPlace
    let schema: OCValue
    let note: String?
    let follows: String?
    /// OpenCode can also wait for as long as it takes.
    let endless: Bool
    let inherited: OCValue?
    @Binding var value: OCValue?
    @State private var other = false
    @State private var pickingOther = false
    @Environment(OCSettingDraft.self) private var draft

    private static let steps: [Decimal] = [5_000, 10_000, 30_000, 60_000, 120_000, 300_000, 600_000]

    private var steps: [Decimal] {
        var extra: [Decimal] = []
        if case .number(let now) = value, !Self.steps.contains(now) { extra.append(now) }
        if case .number(let main) = inherited, !Self.steps.contains(main), !extra.contains(main) { extra.append(main) }
        return extra.isEmpty ? Self.steps : (Self.steps + extra).sorted()
    }
    private var options: [OCSettingMenuRow.Option] {
        steps.map { .init(value: .number($0), title: OCSettingWords.wait($0)) }
            + (endless ? [.init(value: false, title: String(localized: "No limit"))] : [])
            + [.init(value: "other", title: String(localized: "Other…"))]
    }

    var body: some View {
        OCSettingMenuRow(title: place.title, note: note, options: options, follows: follows, inherited: inherited,
                         value: Binding(get: { other ? "other" : value }, set: { picked in
                             draft.forget(below: place.path)
                             other = picked == "other"
                             if other {
                                 if case .number = value {} else {
                                     pickingOther = true
                                     value = nil
                                     draft.note(String(localized: "Seconds needs a number."), at: place.path)
                                 }
                             } else {
                                 value = picked
                             }
                         }))
        .onChange(of: value) { _, now in
            if pickingOther { pickingOther = false; return }
            if other, now == nil || now == .bool(false) { other = false }
        }
        if other {
            OCNumberField(title: String(localized: "Seconds"), unit: String(localized: "seconds"), place: place, required: true,
                          accepts: { OCSettingWords.acceptsWait($0, schema: schema, in: draft.schema) },
                          number: Binding(get: { if case .number(let now) = value { now / 1_000 } else { nil } },
                                          set: { value = $0.map { .number($0 * 1_000) } }))
        }
    }
}

// MARK: Typing

private struct OCSettingNumberRow: View {
    let place: OCSettingPlace
    let schema: OCValue
    let note: String?
    let required: Bool
    let inherited: OCValue?
    @Binding var value: OCValue?
    @Environment(OCSettingDraft.self) private var draft

    private var main: String? { if case .number(let main) = inherited { main.formatted() } else { nil } }

    var body: some View {
        OCNumberField(title: place.title, note: note, unit: OCSettingWords.unit(place.name), place: place, required: required,
                      prompt: main,
                      accepts: { draft.schema.accepts(.number($0), at: schema) },
                      number: Binding(get: { if case .number(let now) = value { now } else { nil } }, set: { value = $0.map(OCValue.number) }))
    }
}

struct OCNumberField: View {
    let title: String
    var note: String?
    let unit: String?
    let place: OCSettingPlace
    var required = false
    var prompt: String?
    let accepts: (Decimal) -> Bool
    @Binding var number: Decimal?
    @State private var acceptedText: String?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    private var text: Binding<String> {
        Binding(get: {
            draft.unfinishedText(at: place.path) ?? acceptedText ?? number.map { $0.formatted(.number.grouping(.never)) } ?? ""
        }, set: { typed in
            let next = Self.take(typed, at: place.path, title: title, required: required, accepts: accepts, draft: draft)
            if draft.unfinishedText(at: place.path) == nil {
                acceptedText = typed
                if number != next { number = next }
            } else {
                acceptedText = nil
            }
        })
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                if let note { Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text(verbatim: prompt ?? draft.followsTitle).foregroundStyle(palette.muted))
                    .textFieldStyle(.plain).labelsHidden().monospacedDigit()
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .frame(minWidth: 110, maxWidth: 160, minHeight: 44)
                    #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                    #endif
                if let unit, number != nil || prompt != nil { Text(verbatim: unit).font(.callout).foregroundStyle(palette.muted) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 3).frame(minHeight: 50)
        .onChange(of: number) { _, now in
            if let acceptedText, Self.read(acceptedText) != now { self.acceptedText = nil }
        }
    }

    static func take(_ typed: String, at path: [String], title: String, required: Bool,
                     accepts: (Decimal) -> Bool, draft: OCSettingDraft) -> Decimal? {
        let clean = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            draft.note(required ? String(localized: "\(title) needs a number.") : nil, at: path, text: typed)
            return nil
        }
        if let read = Self.read(clean), accepts(read) {
            draft.note(nil, at: path)
            return read
        }
        draft.note(String(localized: "\(title) can’t be “\(clean)”."), at: path, text: typed)
        return nil
    }

    private static func read(_ text: String) -> Decimal? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return try? Decimal(clean, format: .number, lenient: false)
    }
}

private struct OCSettingTextRow: View {
    let place: OCSettingPlace
    let note: String?
    let suggestions: [String]
    let required: Bool
    let inherited: OCValue?
    @Binding var value: OCValue?
    let secret: Bool
    @State private var reveals = false
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var long: Bool { ["system", "template", "prompt", "description"].contains(place.name) }
    private var text: Binding<String> {
        Binding(get: { value?.string ?? "" }, set: { typed in value = typed.isEmpty && !required ? nil : .string(typed) })
    }
    private var prompt: Text {
        let main = inherited?.string.map { $0.count > 200 ? String($0.prefix(200)) + "…" : $0 }
        return Text(verbatim: main ?? (required ? "" : draft.followsTitle)).foregroundStyle(palette.muted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: place.title).font(.subheadline).foregroundStyle(palette.muted).accessibilityHidden(true)
            HStack(spacing: 8) {
                field
                if secret {
                    Button(reveals ? "Hide" : "Show", systemImage: reveals ? "eye.slash" : "eye") { reveals.toggle() }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(palette.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                if !suggestions.isEmpty {
                    Menu {
                        ForEach(suggestions, id: \.self) { choice in
                            Button(OCSettingWords.choice(choice, of: place.name)) { value = .string(choice) }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .accessibilityLabel("Suggestions for \(place.title)")
                }
            }
            if let note { Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted) }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    @ViewBuilder private var field: some View {
        Group {
            if secret, !reveals { SecureField(place.title, text: text, prompt: prompt) }
            else if long { TextField(place.title, text: text, prompt: prompt, axis: .vertical).lineLimit(1...14).ocShiftReturn() }
            else {
                TextField(place.title, text: text, prompt: prompt).autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(["url", "baseURL", "issuer"].contains(place.name) ? .URL : .default)
                    #endif
            }
        }
        .textFieldStyle(.plain).labelsHidden().frame(minHeight: 30)
    }
}

/// Several words on one line: a command, or file types.
private struct OCSettingLineRow: View {
    let place: OCSettingPlace
    let note: String?
    let required: Bool
    let inherited: OCValue?
    @Binding var value: OCValue?
    @State private var typed: String?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var command: Bool { place.name == "command" }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: place.title).font(.subheadline).foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField(place.title, text: Binding(get: { typed ?? value.map(line) ?? "" }, set: take),
                      prompt: Text(verbatim: inherited.map(line) ?? example).foregroundStyle(palette.muted), axis: .vertical)
                .textFieldStyle(.plain).labelsHidden().autocorrectionDisabled()
                .font(command ? .callout.monospaced() : .body).frame(minHeight: 30)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if let note { Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted) }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .onChange(of: value) { _, now in
            if let typed, words(typed) != (now?.array.compactMap(\.string) ?? []) {
                self.typed = nil
                draft.note(nil, at: place.path)
            }
        }
    }

    private func take(_ text: String) {
        typed = text
        guard let words = words(text) else {
            draft.note(String(localized: "\(place.title) has a quotation mark that isn’t closed."), at: place.path)
            return
        }
        draft.note(nil, at: place.path)
        let next: OCValue? = words.isEmpty && !required ? nil : .array(words.map(OCValue.string))
        if next != value { value = next }
    }

    private var example: String {
        switch place.name {
        case "command": "npx -y …"
        default: required ? "" : draft.followsTitle
        }
    }

    private func line(_ value: OCValue) -> String {
        let words = value.array.compactMap(\.string)
        return command ? OCCommandLine.join(words) : words.joined(separator: ", ")
    }

    private func words(_ text: String) -> [String]? {
        if command { return OCCommandLine.split(text) }
        return text.split { $0 == "," || $0.isWhitespace }.map(String.init)
    }
}

/// Short words that read better side by side than one below the other.
private struct OCSettingChipsRow: View {
    let place: OCSettingPlace
    let inherited: OCValue?
    @Binding var value: OCValue?
    @State private var text = ""
    @State private var adding = false
    @FocusState private var typing: Bool
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var words: [String] { value?.array.compactMap(\.string) ?? [] }
    private var entered: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let shown = OCSettingRow.fileTypes(value, inherited: inherited)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: place.title).font(.subheadline).foregroundStyle(palette.muted)
            if shown.fromMain { Text("From main Settings").font(.footnote).foregroundStyle(palette.muted) }
            OCFlow(spacing: 8) {
                ForEach(shown.words, id: \.self) { word in
                    if shown.fromMain {
                        chip(word, removable: false)
                    } else {
                        Button { write(words.filter { $0 != word }) } label: {
                            chip(word, removable: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(word)")
                    }
                }
                if adding {
                    TextField(".swift", text: $text)
                        .textFieldStyle(.plain).autocorrectionDisabled().focused($typing)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit(add)
                        .frame(width: 90).frame(minHeight: 44)
                        .onAppear { typing = true }
                        .accessibilityLabel("File type")
                }
                Button("Add") { if adding { add() } else { adding = true } }
                    .font(.callout.weight(.semibold)).foregroundStyle(palette.accentInk).buttonStyle(.plain)
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .disabled(adding && entered.isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .onChange(of: entered) { _, left in
            draft.note(left.isEmpty ? nil : String(localized: "Add “\(left)” or clear it before you save."), at: place.path + ["+"])
        }
        .onDisappear { draft.note(nil, at: place.path + ["+"]) }
    }

    private func chip(_ word: String, removable: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: word)
            if removable { Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(palette.muted) }
        }
        .font(.callout).padding(.horizontal, 12).frame(minHeight: 36)
        .background(palette.subtle, in: Capsule()).frame(minHeight: 44).contentShape(Rectangle())
    }

    private func add() {
        let new = entered.split { $0 == "," || $0.isWhitespace }.map(String.init).filter { !words.contains($0) }
        if !new.isEmpty { write(words + new) }
        text = ""
        adding = false
    }

    private func write(_ words: [String]) { value = words.isEmpty ? nil : .array(words.map(OCValue.string)) }
}

/// Puts views side by side and goes on below when the line is full.
private struct OCFlow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, origin) in zip(subviews, place(subviews, width: bounds.width).origins) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                       proposal: ProposedViewSize(width: min(view.sizeThatFits(.unspecified).width, bounds.width), height: nil))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let natural = view.sizeThatFits(.unspecified)
            let size = natural.width > width ? view.sizeThatFits(ProposedViewSize(width: width, height: nil)) : natural
            if x > 0, x + size.width > width {
                x = 0
                y += line + spacing
                line = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + line))
    }
}

private struct OCTimeZonePage: View {
    let follows: String
    @Binding var value: OCValue?
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let words = query.split(whereSeparator: \.isWhitespace)
        let zones = TimeZone.knownTimeZoneIdentifiers.filter { zone in
            words.allSatisfy { zone.replacingOccurrences(of: "_", with: " ").localizedStandardContains($0) }
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                OCSettingsSearchField(prompt: "Search cities", query: $query).padding(.bottom, 12)
                if words.isEmpty { choice(follows, nil) }
                ForEach(zones, id: \.self) { choice($0.replacingOccurrences(of: "_", with: " "), .string($0)) }
                if zones.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .ocSettingsColumn()
        }
        .background(palette.background)
        .navigationTitle("Time zone")
        .ocEscapeGoesBack()
    }

    private func choice(_ title: String, _ zone: OCValue?) -> some View {
        Button {
            value = zone
            dismiss()
        } label: { OCSettingsLine(title: title, indicator: value == zone ? "checkmark" : nil) }
        .buttonStyle(.plain)
        .accessibilityAddTraits(value == zone ? .isSelected : [])
    }
}

// MARK: Values OpenCode only passes on

/// A value OpenCode doesn't describe, such as an option of a plugin. Its kind comes from the owner.
struct OCAnythingRow: View {
    let place: OCSettingPlace
    var inherited: OCValue? = nil
    @Binding var value: OCValue?
    var remove: (() -> Void)?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private enum Kind: String, CaseIterable, Identifiable {
        case text, number, flag, group, list
        var id: Self { self }
        var title: String {
            switch self {
            case .text: String(localized: "Text")
            case .number: String(localized: "Number")
            case .flag: String(localized: "On or off")
            case .group: String(localized: "Group")
            case .list: String(localized: "List")
            }
        }
        var schema: OCValue {
            switch self {
            case .text: ["type": "string"]
            case .number: ["type": "number"]
            case .flag: ["type": "boolean"]
            case .group: ["type": "object", "additionalProperties": [:]]
            case .list: ["type": "array", "items": [:]]
            }
        }
        var start: OCValue {
            switch self {
            case .text: ""
            case .number: 0
            case .flag: true
            case .group: [:]
            case .list: []
            }
        }
        init(_ value: OCValue?) {
            self = switch value {
            case .number: .number
            case .bool: .flag
            case .object: .group
            case .array, .settingRows: .list
            default: .text
            }
        }
    }

    var body: some View {
        let kind = Kind(value ?? inherited)
        HStack(spacing: 0) {
            Group {
                if value == .null { OCHiddenRow(title: place.title) { value = "" } }
                else { OCSettingRow(place: place, schema: kind.schema, required: inherited == nil, inherited: inherited, value: $value) }
            }
            .frame(maxWidth: .infinity)
            Menu {
                Picker("Kind", selection: Binding(get: { kind }, set: { next in
                    guard next != kind else { return }
                    draft.forget(below: place.path)
                    value = next.start
                })) { ForEach(Kind.allCases) { Text(verbatim: $0.title).tag($0) } }
                .pickerStyle(.inline)
                if let remove, value != nil {
                    Divider()
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        draft.forget(below: place.path)
                        remove()
                    }
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).padding(.trailing, 4)
            .accessibilityLabel("Options for \(place.title)")
        }
    }
}

// MARK: In short

/// What a value comes down to, for the end of a row.
enum OCSettingSummary {
    static func text(_ value: OCValue?, at place: OCSettingPlace) -> String? {
        switch value {
        case nil: return nil
        case .null: return String(localized: "Hidden")
        case .bool(let on): return on ? String(localized: "On") : String(localized: "Off")
        case .string(let text): return OCSettingWords.choice(text, of: place.name) == OCSettingWords.plain(text) ? short(text) : OCSettingWords.choice(text, of: place.name)
        case .number(let number): return OCSettingWords.isWait(place.name) ? OCSettingWords.wait(number) : number.formatted()
        case .array(let items): return items.isEmpty ? nil : items.count.formatted()
        case .settingRows(let items): return items.isEmpty ? nil : items.count.formatted()
        case .object(let map):
            if let servers = map["servers"]?.object { return servers.isEmpty ? nil : servers.count.formatted() }
            return map.isEmpty ? nil : String(localized: "Custom")
        }
    }

    /// A name for a row in a list without names.
    static func title(_ item: OCValue) -> String? {
        if let own = bundled(item) { return own.title }
        if let text = item.string { return short(fileName(text) ?? text) }
        for name in ["package", "action", "id", "path", "repository", "name"] {
            if let text = item[name].string, !text.isEmpty {
                return name == "action" ? OCSettingWords.plain(text) : short(fileName(text) ?? text)
            }
        }
        return nil
    }

    /// A plugin that came with Unbound is a file in the app's own folder, which says nothing to the owner.
    private static func bundled(_ item: OCValue) -> OCPlugin? {
        guard let target = item.string ?? item["package"].string,
              let package = OCPluginBundle.Package.allCases.first(where: { $0.namesArchive(target) }) else { return nil }
        return OCPlugin.catalog.first { $0.id == package.id }
    }

    private static func fileName(_ address: String) -> String? {
        guard address.hasPrefix("file:"), let last = address.split(separator: "/").last else { return nil }
        return String(last).removingPercentEncoding ?? String(last)
    }

    static func note(_ item: OCValue?) -> String? {
        guard let item else { return nil }
        if bundled(item) != nil { return String(localized: "Comes with Unbound") }
        for name in ["description", "resource", "url", "repository", "path", "issuer"] {
            if let text = item[name].string, !text.isEmpty { return short(text) }
        }
        let command = item["command"].array.compactMap(\.string)
        return command.isEmpty ? item.string.map(short) : short(OCCommandLine.join(command))
    }

    private static func short(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > 90 ? String(line.prefix(90)) + "…" : line
    }
}
