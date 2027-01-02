import SwiftUI

/// Everything inside a setting, or inside one part of it, as cards of rows.
struct OCSettingContent: View {
    let place: OCSettingPlace
    let schema: OCValue
    let inherited: OCValue?
    @Binding var value: OCValue?
    /// An entry the owner named or added. It stays when nothing is left in it.
    var isEntry = false
    var heading: String?
    @Environment(OCSettingDraft.self) private var draft

    var body: some View {
        if value == .null {
            OCSettingsGroup(heading) { OCHiddenRow(title: place.title) { value = draft.schema.start(schema) } }
        } else {
            switch draft.schema.shape(schema) {
            case .fields(let fields):
                OCSettingFields(place: place, fields: fields, inherited: inherited, value: $value, keepsEmpty: isEntry, heading: heading)
            case .entries(let entry):
                OCSettingEntries(place: place, schema: entry, inherited: inherited, value: $value, keepsEmpty: isEntry, heading: heading)
            case .items(let item):
                OCSettingItems(place: place, schema: item, inherited: inherited, value: $value, heading: heading)
            case .texts:
                OCSettingTexts(place: place, inherited: inherited, value: $value, heading: heading)
            case .choices(let choices):
                OCSettingChoices(place: place, choices: choices, inherited: inherited, value: $value, heading: heading)
            case .oneOf(let branches):
                OCSettingUnion(place: place, branches: branches, inherited: inherited, value: $value, isEntry: isEntry, heading: heading)
            case .anything:
                OCSettingsGroup(heading) { OCAnythingRow(place: place, inherited: inherited, value: $value) }
            case .flag, .choice, .model, .number, .text:
                OCSettingsGroup(heading) {
                    OCSettingRow(place: place, schema: schema, required: isEntry, inherited: inherited, value: $value)
                }
            }
        }
    }
}

/// The parts of one object. Short ones come first, small groups below them, and large ones on a page of their own.
private struct OCSettingFields: View {
    let place: OCSettingPlace
    let fields: [OCSettingField]
    let inherited: OCValue?
    @Binding var value: OCValue?
    let keepsEmpty: Bool
    let heading: String?
    /// The row that switches between kinds of the same thing.
    var kind: OCSettingKind?
    @Environment(OCSettingDraft.self) private var draft

    private enum Look { case row, section, page }

    private func look(_ field: OCSettingField) -> Look {
        switch draft.schema.shape(field.schema) {
        case .flag, .choice, .model, .number, .text: .row
        case .texts: ["command", "extensions", "effort", "env"].contains(field.name) ? .row : .section
        case .choices: .section
        case .fields(let inner): inner.count <= 4 && inner.allSatisfy { draft.schema.shape($0.schema).isLeaf } ? .section : .page
        case .entries(let entry): if case .text = draft.schema.shape(entry) { .section } else { .page }
        case .oneOf(let branches): branches.allSatisfy { $0.fixed != nil || draft.schema.shape($0.schema).isLeaf } ? .row : .page
        case .items, .anything: .page
        }
    }

    var body: some View {
        // Nothing else matters for a connection this project leaves out.
        let leftOut = off != nil && value == off
        let open = fields.filter { !leftOut || $0.name == "disabled" }.filter { kind == nil || kind?.tags.contains($0.name) != true }
        let rows = open.filter { look($0) == .row }
        // Whether something is used at all stands apart from how it is set up.
        let apart = heading == nil && rows.contains { $0.name == "disabled" }
        let main = rows.filter { !(apart && $0.name == "disabled") }
        VStack(alignment: .leading, spacing: 20) {
            if apart { OCSettingsGroup { row("disabled", schema: ["type": "boolean"], required: false) } }
            if !main.isEmpty || kind != nil && !leftOut {
                OCSettingsGroup(heading) {
                    if let kind { OCSettingKindRow(kind: kind) }
                    ForEach(main) { row($0.name, schema: $0.schema, required: $0.required) }
                }
            }
            ForEach(open.filter { look($0) == .section }) { field in
                OCSettingContent(place: place.field(field.name), schema: field.schema, inherited: inherited?.object[field.name],
                                 value: binding(field.name), heading: OCSettingWords.title(field.name, in: place.name))
            }
            let pages = open.filter { look($0) == .page }
            if !pages.isEmpty {
                OCSettingsGroup {
                    ForEach(pages) { field in
                        OCSettingLink(place: place.field(field.name), schema: field.schema, inherited: inherited?.object[field.name],
                                      value: binding(field.name))
                    }
                }
            }
        }
    }

    /// How a project says that it doesn't use this connection of the main settings.
    private var off: OCValue? {
        guard draft.project != nil, inherited != nil, place.path.count == 3, place.path[1] == "servers" else { return nil }
        return draft.switchedOff(place.path[2])
    }

    private func row(_ name: String, schema: OCValue, required: Bool) -> some View {
        OCSettingRow(place: place.field(name), schema: schema, required: required, inherited: inherited?.object[name], value: binding(name))
    }

    private func binding(_ name: String) -> Binding<OCValue?> {
        Binding(get: { value?.object[name] }, set: { new in
            if name == "disabled", let off, let inherited {
                if new == true {
                    value = draft.disabledConnection(value, inherited: inherited, off: off, at: place.path)
                    return
                }
                if value == off { value = nil; return }
            }
            var map = value?.object ?? [:]
            map[name] = new
            value = map.isEmpty && !keepsEmpty ? nil : .object(map)
        })
    }
}

/// A part with a page of its own.
struct OCSettingLink: View {
    let place: OCSettingPlace
    let schema: OCValue
    let inherited: OCValue?
    @Binding var value: OCValue?
    var note: String?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCPageLink {
            OCSettingEntryPage(draft: draft, place: place, schema: schema, inherited: inherited, value: $value, isNew: false)
        } label: {
            OCSettingsLine(title: place.title, note: note ?? OCSettingWords.note(place.name),
                           value: OCSettingSummary.text(value ?? inherited, at: place),
                           dot: draft.project != nil && value != nil ? palette.accent : nil)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("native-setting.open." + place.path.joined(separator: "."))
    }
}

// MARK: Kinds

/// Several ways to write the same thing, such as a connection on the web or on the server.
struct OCSettingKind {
    let title: String
    let options: [OCSettingBranch]
    /// What following the main settings is called, where that is possible.
    let follows: String?
    let selection: Binding<Int?>
    /// Named by the kind itself, so they need no row.
    let tags: Set<String>
}

private struct OCSettingKindRow: View {
    let kind: OCSettingKind

    var body: some View {
        Menu {
            Picker(kind.title, selection: kind.selection) {
                if let follows = kind.follows { Text(verbatim: follows).tag(Int?.none) }
                ForEach(kind.options) { Text(verbatim: $0.title).tag(Int?.some($0.id)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            OCSettingsLine(title: kind.title, value: kind.options.first { $0.id == kind.selection.wrappedValue }?.title ?? kind.follows,
                           indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityIdentifier("native-setting.kind")
    }
}

private struct OCSettingUnion: View {
    let place: OCSettingPlace
    let branches: [OCSettingBranch]
    let inherited: OCValue?
    @Binding var value: OCValue?
    let isEntry: Bool
    let heading: String?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    private var current: OCSettingBranch? { value.flatMap { draft.schema.branch(of: $0, in: branches) } }
    private var inheritedBranch: OCSettingBranch? { inherited.flatMap { draft.schema.branch(of: $0, in: branches) } }
    private var follows: String? {
        if !isEntry { return draft.followsTitle }
        guard value == nil else { return nil }
        guard let inheritedBranch else { return draft.followsTitle }
        return "\(draft.followsTitle) (\(inheritedBranch.title))"
    }
    private var selection: Binding<Int?> {
        Binding(get: { current?.id }, set: { id in
            guard id != current?.id else { return }
            draft.forget(below: place.path)
            guard let id, let branch = branches.first(where: { $0.id == id }) else { value = nil; return }
            let inheritedCopy: OCValue?
            // Map settings inherit key-by-key, so starting "My choice" must not clone secret-stripped main entries.
            if case .entries = draft.schema.shape(branch.schema) { inheritedCopy = nil }
            else { inheritedCopy = inherited.map(OCSettingDraft.copy) }
            value = branch.fixed ?? draft.schema.start(branch.schema, keeping: value ?? inheritedCopy)
        })
    }
    /// On and off first, then what the owner sets up.
    private var ordered: [OCSettingBranch] { branches.filter { $0.fixed != nil } + branches.filter { $0.fixed == nil } }
    private var kind: OCSettingKind {
        .init(title: OCSettingWords.title("type", in: place.name), options: ordered,
              follows: follows, selection: selection, tags: Set(current?.tags.keys.map { $0 } ?? []))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !isEntry, heading == nil, branches.contains(where: { $0.fixed?.bool != nil }), !typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(place.title, selection: selection) {
                        Text(verbatim: draft.project == nil ? String(localized: "Default") : String(localized: "Main")).tag(Int?.none)
                        ForEach(ordered) { Text(verbatim: $0.title).tag(Int?.some($0.id)) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityIdentifier("native-setting.segments")
                    if draft.project != nil {
                        Text("Main Settings: \(OCSettingSummary.text(inherited, at: place) ?? String(localized: "Default"))")
                            .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16)
                    }
                }
                if let current, current.fixed == nil { open(current, kind: nil) }
            } else if let current, current.fixed == nil {
                open(current, kind: kind)
            } else {
                OCSettingsGroup(heading) { OCSettingKindRow(kind: kind) }
            }
        }
    }

    @ViewBuilder private func open(_ branch: OCSettingBranch, kind: OCSettingKind?) -> some View {
        if case .fields(let fields) = draft.schema.shape(branch.schema) {
            OCSettingFields(place: place, fields: fields, inherited: inherited, value: $value, keepsEmpty: true, heading: heading, kind: kind)
        } else {
            if let kind { OCSettingsGroup(heading) { OCSettingKindRow(kind: kind) } }
            OCSettingContent(place: place, schema: branch.schema, inherited: inherited, value: $value, isEntry: true)
        }
    }
}

// MARK: Named entries

private struct OCSettingEntries: View {
    let place: OCSettingPlace
    let schema: OCValue
    let inherited: OCValue?
    @Binding var value: OCValue?
    let keepsEmpty: Bool
    let heading: String?
    @State private var naming = false
    @State private var opened: String?
    @FocusState private var typing: Bool
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var names: [String] { Set(value?.object.keys.map { $0 } ?? []).union(inherited?.object.keys.map { $0 } ?? []).sorted() }
    private var name: Binding<String> {
        Binding(get: { draft.unfinishedText(at: place.path) ?? "" }, set: { draft.nameEntry($0, at: place.path) })
    }
    private var newName: String { name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var plain: Bool { if case .text = draft.schema.shape(schema) { true } else { false } }
    private var open: Bool { if case .anything = draft.schema.shape(schema) { true } else { false } }
    /// Few enough parts to show them all on one page.
    private var together: Bool { ["formatter", "lsp"].contains(place.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if together {
                ForEach(names, id: \.self) { whole($0) }
                OCSettingsGroup { add }
            } else {
                OCSettingsGroup(heading) {
                    ForEach(names, id: \.self) { name in
                        if plain { pair(name) }
                        else if open {
                            OCAnythingRow(place: place.entry(name), inherited: inherited?.object[name], value: binding(name)) {
                                binding(name).wrappedValue = nil
                            }
                        }
                        else { link(name) }
                    }
                    add
                }
            }
        }
        .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let opened {
                OCSettingEntryPage(draft: draft, place: place.entry(opened), schema: schema, inherited: nil, value: binding(opened), isNew: true)
                    .ocTracksSubpage()
            }
        }
    }

    private func whole(_ name: String) -> some View {
        let entry = binding(name), main = inherited?.object[name]
        return VStack(alignment: .leading, spacing: 8) {
            OCSettingContent(place: place.entry(name), schema: schema, inherited: main,
                             value: draft.shown(entry, inherited: main, schema: schema), isEntry: true, heading: Self.title(name))
            if entry.wrappedValue != nil {
                Button(role: .destructive) {
                    draft.forget(below: place.path + [name])
                    entry.wrappedValue = nil
                } label: {
                    Text(main == nil ? "Remove \(Self.title(name))" : "Use the main setting for \(Self.title(name)) again")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.red)
                        .frame(minHeight: 44).padding(.horizontal, 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func link(_ name: String) -> some View {
        let entry = binding(name), main = inherited?.object[name]
        let shown = entry.wrappedValue ?? main
        return OCPageLink {
            OCSettingEntryPage(draft: draft, place: place.entry(name), schema: schema, inherited: main, value: entry, isNew: false)
        } label: {
            OCSettingsLine(title: name, note: OCSettingSummary.note(shown) ?? (entry.wrappedValue == nil ? String(localized: "From main Settings") : nil),
                           value: shown?["disabled"].bool == true ? String(localized: "Off") : draft.project != nil && entry.wrappedValue != nil ? "" : nil,
                           dot: draft.project != nil && entry.wrappedValue != nil ? palette.accent : nil)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("native-setting.entry." + name)
    }

    /// A name with a line of text, such as one header.
    private func pair(_ name: String) -> some View {
        HStack(spacing: 0) {
            OCSettingRow(place: place.entry(name), schema: schema, required: true, inherited: inherited?.object[name], value: binding(name))
            if value?.object[name] != nil {
                OCRemoveButton(name: name) {
                    draft.forget(below: place.path + [name])
                    binding(name).wrappedValue = nil
                }
            }
        }
    }

    @ViewBuilder private var add: some View {
        if naming {
            let taken = value?.object[newName] != nil
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    TextField("Name", text: name)
                        .textFieldStyle(.plain).autocorrectionDisabled().focused($typing)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit(create)
                        .accessibilityIdentifier("native-setting.new-name")
                    Button("Add", action: create).disabled(newName.isEmpty || taken)
                        .foregroundStyle(palette.accentInk).fontWeight(.semibold).buttonStyle(.plain).frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("native-setting.create")
                }
                if taken { Text("This name is already here.").font(.footnote).foregroundStyle(palette.warn) }
            }
            .padding(.horizontal, 16).padding(.vertical, 5)
            .onAppear { typing = true }
        } else {
            OCAddButton(what: OCSettingWords.entry(place.name), another: !names.isEmpty) { naming = true }
        }
    }

    private func create() {
        guard !newName.isEmpty, value?.object[newName] == nil else { return }
        let added = newName
        // A new value starts as text, which can become anything else.
        binding(added).wrappedValue = open ? "" : draft.schema.start(schema, keeping: inherited?.object[added].map(OCSettingDraft.copy))
        name.wrappedValue = ""
        naming = false
        if !together, !plain, !open { opened = added }
    }

    private func binding(_ name: String) -> Binding<OCValue?> {
        Binding(get: { value?.object[name] }, set: { new in
            var map = value?.object ?? [:]
            map[name] = new
            value = map.isEmpty && !keepsEmpty ? nil : .object(map)
        })
    }

    private static func title(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }
}

// MARK: Lists

enum OCSettingItemList {
    static func rows(in value: OCValue?) -> [OCValue.SettingRow] {
        if case .settingRows(let rows) = value { return rows }
        return (value?.array ?? []).map { OCValue.SettingRow(value: $0, originalPath: nil) }
    }

    static func value(_ rows: [OCValue.SettingRow]) -> OCValue? {
        guard !rows.isEmpty else { return nil }
        return rows.contains { $0.originalPath != nil } ? .settingRows(rows) : .array(rows.map(\.value))
    }

    static func move(_ value: OCValue?, index: Int, by step: Int) -> OCValue? {
        var list = rows(in: value)
        guard list.indices.contains(index), list.indices.contains(index + step) else { return value }
        list.swapAt(index, index + step)
        return Self.value(list)
    }

    static func entry(in value: OCValue?, index: Int, originalPath: [String]?, savedIn path: [String]?) -> OCValue.SettingRow? {
        let list = rows(in: value)
        guard list.indices.contains(index) else { return nil }
        let expected: [String]?
        if let path {
            // Masking the saved list gives its rows origins based on their new order.
            if case .settingRows = value { expected = path + [String(index)] } else { expected = nil }
        } else {
            expected = originalPath
        }
        let row = list[index]
        return row.originalPath == expected ? row : nil
    }

    /// Updates an ordered list entry while keeping a removed item from shifting onto the next row during save failure.
    static func update<Row>(_ list: [Row], index: Int, value: Row?, removed: Bool) -> (list: [Row], removed: Bool) {
        var next = list
        if let value {
            if removed {
                next.insert(value, at: min(index, next.count))
                return (next, false)
            }
            if next.indices.contains(index) { next[index] = value } else { next.append(value) }
            return (next, false)
        }
        guard !removed, next.indices.contains(index) else { return (next, removed) }
        next.remove(at: index)
        return (next, true)
    }
}

/// Rows where the order matters, such as rules.
private struct OCSettingItems: View {
    let place: OCSettingPlace
    let schema: OCValue
    let inherited: OCValue?
    @Binding var value: OCValue?
    let heading: String?
    @State private var opened: Open?
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private struct Open: Identifiable {
        let id = UUID()
        let index: Int
        let title: String
        let isNew: Bool
        var originalPath: [String]?
        var revision: Int
        var removed = false
    }

    private var items: [OCValue.SettingRow] { OCSettingItemList.rows(in: value) }
    private var what: String { OCSettingWords.entry(place.name) }

    var body: some View {
        let list = items
        OCSettingsGroup(heading, note: note) {
            ForEach(Array(list.enumerated()), id: \.offset) { index, item in row(index, item, count: list.count) }
            OCAddButton(what: what, another: !list.isEmpty) {
                let index = items.count
                let row = OCValue.SettingRow(value: draft.schema.start(schema), originalPath: nil)
                value = OCSettingItemList.value(items + [row])
                opened = Open(index: index, title: String(localized: "New \(what)"), isNew: true,
                              originalPath: nil, revision: draft.revision)
            }
        }
        .ocPage($opened) { open in
            let entry = entryBinding(for: open)
            OCSettingEntryPage(draft: draft, place: place.entry(String(open.index), title: open.title), schema: schema,
                               inherited: nil, value: entry, isNew: open.isNew)
        }
    }

    private var note: String? {
        if ["permissions", "policies"].contains(place.name) { return String(localized: "When two rules fit, the lower one wins.") }
        guard let count = inherited?.array.count, count > 0 else { return nil }
        return String(localized: "Main Settings: \(count.formatted())")
    }

    private func row(_ index: Int, _ row: OCValue.SettingRow, count: Int) -> some View {
        let item = row.value
        let title = OCSettingSummary.title(item) ?? String(localized: "Number \((index + 1).formatted())")
        return HStack(spacing: 0) {
            Button {
                opened = Open(index: index, title: title, isNew: false, originalPath: row.originalPath, revision: draft.revision)
            } label: {
                OCSettingsLine(title: title, note: OCSettingSummary.note(item),
                               value: item["effect"].string.map { OCSettingWords.choice($0, of: "effect") })
            }
            .buttonStyle(.plain)
            Menu {
                Button("Move up", systemImage: "arrow.up") { value = OCSettingItemList.move(value, index: index, by: -1) }
                    .disabled(index == 0)
                Button("Move down", systemImage: "arrow.down") { value = OCSettingItemList.move(value, index: index, by: 1) }
                    .disabled(index == count - 1)
                Divider()
                Button("Remove", systemImage: "trash", role: .destructive) {
                    draft.forget(below: place.path)
                    update(index, with: nil, removed: false)
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).padding(.trailing, 4)
            .accessibilityLabel("Options for \(title)")
        }
    }

    private func entryBinding(for open: Open) -> Binding<OCValue?> {
        Binding(get: {
            guard let active = opened, active.id == open.id, !active.removed else { return nil }
            return entry(for: active)?.value
        }, set: { new in
            guard var active = opened, active.id == open.id else { return }
            if active.removed {
                guard active.revision == draft.revision else { return }
            } else {
                guard let entry = entry(for: active) else { return }
                active.originalPath = entry.originalPath
                active.revision = draft.revision
                if new == nil { draft.forget(below: place.path) }
            }
            let row = new.map { OCValue.SettingRow(value: $0, originalPath: active.originalPath) }
            let removed = update(active.index, with: row, removed: active.removed)
            if removed != active.removed || opened?.revision != active.revision {
                active.removed = removed
                opened = active
            }
        })
    }

    private func entry(for open: Open) -> OCValue.SettingRow? {
        OCSettingItemList.entry(in: value, index: open.index, originalPath: open.originalPath,
                                savedIn: open.revision == draft.revision ? nil : place.path)
    }

    @discardableResult
    private func update(_ index: Int, with row: OCValue.SettingRow?, removed: Bool) -> Bool {
        let updated = OCSettingItemList.update(items, index: index, value: row, removed: removed)
        value = OCSettingItemList.value(updated.list)
        return updated.removed
    }
}

/// Lines of text, such as folders to leave out.
private struct OCSettingTexts: View {
    let place: OCSettingPlace
    let inherited: OCValue?
    @Binding var value: OCValue?
    let heading: String?
    @State private var text = ""
    @State private var adding = false
    @FocusState private var typing: Bool
    @Environment(OCSettingDraft.self) private var draft
    @Environment(\.duetPalette) private var palette

    private var lines: [String] { value?.array.compactMap(\.string) ?? [] }
    private var kept: Bool { ["instructions", "skills"].contains(place.name) }

    var body: some View {
        let main = inherited?.array.compactMap(\.string) ?? []
        OCSettingsGroup(heading, note: note(main)) {
            ForEach(kept ? main : [], id: \.self) { line in
                OCSettingsLine(title: line, note: String(localized: "From main Settings"), indicator: nil)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(spacing: 0) {
                    Text(verbatim: line).textSelection(.enabled)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).padding(.leading, 16)
                    OCRemoveButton(name: line) {
                        var next = lines
                        next.remove(at: index)
                        write(next)
                    }
                }
            }
            if adding {
                HStack(spacing: 8) {
                    TextField(OCSettingWords.entry(place.name).capitalized, text: $text)
                        .textFieldStyle(.plain).autocorrectionDisabled().focused($typing)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit(add)
                        .accessibilityIdentifier("native-setting.new-line")
                    Button("Add", action: add).disabled(entered.isEmpty)
                        .foregroundStyle(palette.accentInk).fontWeight(.semibold).buttonStyle(.plain).frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 16).padding(.vertical, 5)
                .onAppear { typing = true }
            } else {
                OCAddButton(what: OCSettingWords.entry(place.name), another: !lines.isEmpty) { adding = true }
            }
        }
        // Text left in the field would be lost without a word.
        .onChange(of: entered) { _, left in
            draft.note(left.isEmpty ? nil : String(localized: "Add “\(left)” or clear it before you save."), at: place.path + ["+"])
        }
        .onDisappear { draft.note(nil, at: place.path + ["+"]) }
    }

    private var entered: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func note(_ main: [String]) -> String? {
        if kept || main.isEmpty { return OCSettingWords.note(place.name) }
        return String(localized: "Main Settings: \(main.formatted(.list(type: .and)))")
    }

    private func add() {
        guard !entered.isEmpty else { return }
        if !lines.contains(entered) { write(lines + [entered]) }
        text = ""
        adding = false
    }

    private func write(_ lines: [String]) { value = lines.isEmpty ? nil : .array(lines.map(OCValue.string)) }
}

private struct OCSettingChoices: View {
    let place: OCSettingPlace
    let choices: [String]
    let inherited: OCValue?
    @Binding var value: OCValue?
    let heading: String?
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let main = inherited?.array.compactMap(\.string) ?? []
        let chosen = (value ?? inherited)?.array.compactMap(\.string) ?? []
        OCSettingsGroup(heading) {
            ForEach(choices, id: \.self) { choice in
                let on = chosen.contains(choice)
                Button {
                    let next = choices.filter { $0 == choice ? !on : chosen.contains($0) }
                    // Write [] explicitly when clearing an inherited list so it doesn't fall back to main Settings.
                    value = Set(next) == Set(main) ? nil : .array(next.map(OCValue.string))
                } label: {
                    OCSettingsLine(title: OCSettingWords.choice(choice, of: place.name), indicator: on ? "checkmark" : nil)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

// MARK: Small parts

struct OCAddButton: View {
    let what: String
    let another: Bool
    let action: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: action) {
            Text(another ? "Add another \(what)" : "Add a \(what)").foregroundStyle(palette.accentInk)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).padding(.horizontal, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("native-setting.add")
    }
}

struct OCRemoveButton: View {
    let name: String
    let action: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus.circle").foregroundStyle(palette.muted).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(name)")
        .padding(.trailing, 4)
    }
}

/// A value OpenCode has that is never shown here.
struct OCHiddenRow: View {
    let title: String
    let replace: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            OCSettingsLine(title: title, note: String(localized: "Saved, hidden"), indicator: nil)
            Button("Replace", action: replace)
                .foregroundStyle(palette.accentInk).fontWeight(.semibold).buttonStyle(.plain)
                .frame(minWidth: 44, minHeight: 44).padding(.trailing, 16)
                .accessibilityLabel("Replace \(title)")
        }
    }
}
