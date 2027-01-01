import SwiftUI

/// A device preference for greetings and the Settings button. It is never sent to OpenCode.
enum OCOwnerName {
    static let key = "unbound.ownerName"

    static func initials(_ name: String) -> String? {
        let words = name.split(whereSeparator: \.isWhitespace)
        guard let first = words.first?.first else { return nil }
        let last = words.count > 1 ? words.last?.first : nil
        return ([first] + [last].compactMap { $0 }).map { String($0).uppercased() }.joined()
    }

    static func greeting(_ name: String, at date: Date, calendar: Calendar = .current) -> String {
        let hello = switch calendar.component(.hour, from: date) {
        case 0..<5: "Hello"
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
        guard let first = name.split(whereSeparator: \.isWhitespace).first else { return hello }
        return hello + ", " + first
    }
}

/// The name used for the greeting on this device.
struct OCOwnerNameRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(OCOwnerName.key) private var ownerName = ""
    #if os(macOS)
    @State private var nameReady = false
    #endif

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Text("Your name").accessibilityHidden(true)
            TextField("Name", text: $ownerName)
                .textFieldStyle(.plain)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                .frame(maxWidth: .infinity, minHeight: 32)
                #if os(iOS)
                .textContentType(.givenName)
                #else
                // A Mac page selects its first field when it opens, so one stray key would replace the name.
                .disabled(!nameReady)
                .task {
                    try? await Task.sleep(for: .milliseconds(400))
                    nameReady = true
                }
                #endif
                .accessibilityLabel("Your name")
                .accessibilityIdentifier("settings.ownerName")
        }
        .padding(14)
    }
}

struct OCGeneralSettings: View {
    let device: String
    @AppStorage("duet.app.defaultTab") private var defaultTab: DuetTab = .chat

    var body: some View {
        OCSettingsScroll(title: String(localized: "General")) {
            OCSettingsGroup(note: String(localized: "Used to greet you on \(device.prefix(1).lowercased() + device.dropFirst()).")) {
                OCOwnerNameRow().id("settings.ownerName")
            }
            OCSettingsGroup {
                OCSettingsControl(title: String(localized: "Open Unbound to")) {
                    Picker("Open Unbound to", selection: $defaultTab) {
                        ForEach([DuetTab.chat, .tasks, .make, .sessions]) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("settings.defaultTab")
                }
                .id("settings.defaultTab")
            }
            #if os(iOS)
            if OCCompanionFeatures.included { OCHomeWidgetSettings() }
            #endif
        }
    }
}

struct OCPreferences: View {
    @Environment(\.duetPalette) private var palette
    @AppStorage("unbound.appearance") private var appearance = 0
    @AppStorage("duet.code.fontSize") private var fontSize: Double = 12.5
    @AppStorage("duet.code.fontFamily") private var fontFamily = "SF Mono"
    @AppStorage("duet.code.wrapLines") private var wrapLines = false
    @AppStorage("duet.code.showDiffSigns") private var showDiffSigns = true
    @ScaledMetric(relativeTo: .body) private var scale = 1.0

    private let codeSizes = 10.0...18.0
    private var displaySize: Double { min(max(fontSize.isFinite ? fontSize : 12.5, codeSizes.lowerBound), codeSizes.upperBound) }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Appearance")) {
            OCSettingsGroup {
                OCSettingsControl(title: String(localized: "Color mode")) {
                    Picker("Color mode", selection: $appearance) {
                        Text("System").tag(0)
                        Text("Light").tag(1)
                        Text("Dark").tag(2)
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("settings.appearance")
                }
                .id("settings.appearance")
            }
            DuetVisualThemePicker().id("settings.appStyle")
            OCSettingsGroup(String(localized: "Code")) {
                codeSize.id("settings.codeSize")
                OCSettingsControl(title: String(localized: "Font")) {
                    Picker("Font", selection: Binding { CodeTypeface.resolve(fontFamily) } set: { fontFamily = $0.rawValue }) {
                        ForEach(CodeTypeface.installed, id: \.self) { font in
                            Text(font.rawValue).tag(font)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("settings.codeFont")
                }
                .id("settings.codeFont")
                OCSettingsSwitch(title: String(localized: "Wrap long lines"), isOn: $wrapLines, id: "settings.codeWrap")
                    .id("settings.codeWrap")
                OCSettingsSwitch(title: String(localized: "Show + and − in changes"), isOn: $showDiffSigns, id: "settings.codeDiffSigns")
                    .id("settings.codeDiffSigns")
            }
            preview
        }
    }

    private var codeSize: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Code size").foregroundStyle(palette.ink)
                Spacer(minLength: 6)
                Text("\(displaySize.formatted(.number.precision(.fractionLength(0...1)))) pt")
                    .font(.callout.monospacedDigit()).foregroundStyle(palette.muted)
            }
            .accessibilityHidden(true)
            Slider(value: Binding { displaySize } set: { fontSize = $0 }, in: codeSizes, step: 0.5) { Text("Code size") }
                .labelsHidden()
                .tint(palette.accentInk)
                .accessibilityIdentifier("settings.codeSize")
            Text("Chat text follows this device’s text size.")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    private var preview: some View {
        OCSettingsCard {
            Group {
                if wrapLines {
                    snippet.fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.horizontal) { snippet.fixedSize(horizontal: true, vertical: true) }
                        .scrollBounceBehavior(.basedOnSize)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("settings.codePreview")
        }
    }

    private var snippet: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: (showDiffSigns ? "− " : "") + "let instructions = globalInstructions")
                .foregroundStyle(palette.warn)
            Text(verbatim: (showDiffSigns ? "+ " : "") + "let instructions = projectInstructions ?? globalInstructions")
                .foregroundStyle(palette.ok)
        }
        .font(CodeTypeface.resolve(fontFamily).font(size: displaySize * scale))
        .padding(16)
    }
}

struct OCSettingsCard<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(verbatim: title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.muted)
                    .padding(.leading, 16)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .duetCard(cornerRadius: 18)
        }
    }
}
