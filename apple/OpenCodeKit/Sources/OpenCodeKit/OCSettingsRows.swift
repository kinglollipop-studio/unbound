import SwiftUI

/// Rows on one card, with an optional heading above and a note below.
struct OCSettingsGroup<Content: View>: View {
    var title: String?
    var note: String?
    var separatorInset: CGFloat
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    init(_ title: String? = nil, note: String? = nil, separatorInset: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.separatorInset = separatorInset
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OCSettingsCard(title) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().overlay(palette.border).padding(.leading, separatorInset) }
                        row
                    }
                }
            }
            if let note {
                Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
            }
        }
    }
}

/// One setting: its name, the value it has now, and a second line only when the name needs explaining.
struct OCSettingsLine: View {
    let title: String
    var icon: String?
    var note: String?
    var noteLineLimit: Int?
    var value: String?
    /// The model that takes over from the value.
    var next: String?
    /// A colored dot before the value, for something that can be up or down.
    var dot: Color?
    var warning: String?
    var indicator: String? = "chevron.forward"
    var indicatorTint: Color?
    var destructive = false
    var bookClose: OCQuietMark?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var symbol: CGFloat = 17

    static func iconWidth(for symbol: CGFloat) -> CGFloat { min(max(symbol * 1.5, 26), 44) }

    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                rowIcon(icon)
                    .frame(width: Self.iconWidth(for: symbol))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            name.fixedSize()
                            Spacer(minLength: 0)
                            current.fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        name
                        current
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let note, !note.isEmpty {
                    Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted)
                        .lineLimit(noteLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let next {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "arrow.left.arrow.right").font(.caption2).accessibilityHidden(true)
                        Text(verbatim: next).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(palette.muted)
                }
                if let warning {
                    Text(verbatim: warning).font(.subheadline).foregroundStyle(palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let indicator {
                Image(systemName: indicator)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(indicatorTint ?? palette.faint)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func rowIcon(_ icon: String) -> some View {
        let glyph = Image(systemName: icon)
            .font(.system(size: min(symbol, 30)))
            .foregroundStyle(palette.muted)
        if let bookClose {
            glyph.ocQuietIcon(bookClose) { layer, environment in
                OCRepositoryCopyMark.draw(in: layer, ink: palette.muted.resolve(in: environment).cgColor,
                                          paper: palette.surface.resolve(in: environment).cgColor)
            }
        } else { glyph }
    }

    private var name: some View {
        Text(verbatim: title).font(.body).foregroundStyle(destructive ? Color.red : palette.ink)
    }

    @ViewBuilder private var current: some View {
        if let value {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let dot {
                    // Sits on the first line, however many lines the words need.
                    Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(dot)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                        .accessibilityHidden(true)
                }
                Text(verbatim: value).font(.callout).foregroundStyle(palette.muted)
            }
        }
    }
}

/// A setting that is on or off, lined up with the rows around it.
struct OCSettingsSwitch: View {
    let title: String
    var note: String?
    @Binding var isOn: Bool
    let id: String
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).foregroundStyle(palette.ink)
                if let note { Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(OCRowSwitch())
        .padding(.horizontal, 16).padding(.vertical, 9)
        .frame(minHeight: 50)
        .accessibilityIdentifier(id)
    }
}

/// A setting with a control of its own at the end of the row.
struct OCSettingsControl<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control
    @Environment(\.duetPalette) private var palette

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { name; Spacer(minLength: 0); control }
            VStack(alignment: .leading, spacing: 6) { name; control }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Plain words and a small arrow, like the menus in other rows, not the Mac's gray button.
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 7)
        .frame(minHeight: 50)
    }

    private var name: some View { Text(verbatim: title).foregroundStyle(palette.ink).accessibilityHidden(true) }
}

/// One of several answers, with a checkmark on the chosen one.
struct OCSettingsChoice: View {
    let title: String
    var note: String?
    let selected: Bool
    let choose: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).fontWeight(selected ? .semibold : .regular)
                    if let note { Text(verbatim: note).font(.subheadline).foregroundStyle(palette.muted) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark").font(.callout.weight(.semibold)).foregroundStyle(palette.accentInk)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(palette.ink)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Words on a page that has nothing else to show, or a problem under the rows.
struct OCSettingsProblem: View {
    let text: String
    var retry: (() -> Void)?
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(palette.warn)
                .fixedSize(horizontal: false, vertical: true)
            if let retry { Button("Try again", action: retry).buttonStyle(.borderless) }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("settings.problem")
    }
}

/// A search field that filters the page it sits on.
struct OCSettingsSearchField: View {
    let prompt: String
    @Binding var query: String
    var id = "settings.search"
    var submit: () -> Void = {}
    @FocusState private var typing: Bool
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField(prompt, text: $query, prompt: Text(verbatim: prompt).foregroundStyle(palette.muted))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .foregroundStyle(palette.ink)
                .submitLabel(.search)
                .focused($typing)
                .onSubmit { typing = false; submit() }
                .accessibilityIdentifier(id)
            if !query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: Self.height)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.muted)
                    .accessibilityIdentifier(id + ".clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, query.isEmpty ? 14 : 0)
        .frame(minHeight: Self.height)
        .background(palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
    }

    #if os(macOS)
    private static let height: CGFloat = 34
    #else
    private static let height: CGFloat = 44
    #endif
}

/// The scrolling page every group of settings sits on.
struct OCSettingsScroll<Content: View>: View {
    let title: String
    var anchorReady = true
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocSettingsJump) private var jump

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }.ocSettingsColumn()
            }
            .task(id: anchorReady ? jump : nil) {
                guard anchorReady, let jump else { return }
                await Task.yield()
                if !Task.isCancelled { reader.scrollTo(jump.row, anchor: .center) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

struct OCSettingsJump: Equatable {
    let row: String
    private let request = UUID()

    init(row: String) { self.row = row }
}

extension EnvironmentValues {
    @Entry var ocSettingsJump: OCSettingsJump?
}

extension View {
    /// The column every settings page shares.
    func ocSettingsColumn() -> some View {
        frame(maxWidth: 650)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
    }
}
