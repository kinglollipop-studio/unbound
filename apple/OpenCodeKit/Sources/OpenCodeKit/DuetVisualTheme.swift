import SwiftUI

/// A device preference independent of the System, Light and Dark setting.
public enum DuetVisualTheme: RawRepresentable, CaseIterable, Identifiable, Hashable, Sendable {
    case unbound
    case classic
    case additional

    public static var allCases: [Self] { choices(in: .current) }

    static func choices(in profile: OCBuildProfile) -> [Self] {
        profile.customTheme == nil ? [.unbound, .classic] : [.unbound, .classic, .additional]
    }

    public init?(rawValue: String) { self.init(rawValue: rawValue, profile: .current) }

    init?(rawValue: String, profile: OCBuildProfile) {
        switch rawValue {
        case "unbound": self = .unbound
        case "classic": self = .classic
        default:
            guard rawValue == profile.customTheme?.storageAlias else { return nil }
            self = .additional
        }
    }

    public var rawValue: String { storedValue(in: .current) }

    func storedValue(in profile: OCBuildProfile) -> String {
        switch self {
        case .unbound: "unbound"
        case .classic: "classic"
        case .additional: profile.customTheme?.storageAlias ?? "additional"
        }
    }

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .unbound: "Unbound"
        case .classic: "Classic"
        case .additional: OCBuildProfile.current.customTheme?.title ?? "Unbound"
        }
    }
}

extension DuetPalette {
    static let additionalDay = additional(dark: false)
    static let additionalNight = additional(dark: true)

    // Signal color belongs to activity and outstanding decisions. Keep
    // links blue, actions ink, and reserve success green for actual status.
    var nightInk: Bool { ink == Self.unboundNight.ink || ink == Self.dark.ink || ink == Self.additionalNight.ink }
    var taskPaper: Color {
        theme == .unbound && nightInk ? Color(duetHex: 0x171719) : surface
    }
    var taskReply: Color {
        theme == .unbound && nightInk ? Color(duetHex: 0x363638) : assistantBubble
    }

    var attentionDot: Color {
        switch theme {
        case .unbound: Color(duetHex: nightInk ? 0xFF9375 : 0xF15332)
        case .classic: .accentColor
        case .additional: accent
        }
    }
    var countFill: Color {
        theme == .unbound ? Color(duetHex: nightInk ? 0xBA5936 : 0xC83D17) : accent
    }
    /// Small text that asks for a decision. It stays readable on a selected row.
    var needsYouInk: Color { theme == .unbound ? accent : accentInk }
    var selectedDock: Color { theme == .unbound ? accentSoft : subtle }
    /// Warm paper stays with decisions, so an ordinary selection never looks urgent.
    var markSpark: Color { theme == .unbound ? attentionDot : accent }

    var badgeInk: Color {
        switch theme {
        case .unbound: .white
        case .additional: Color(duetHex: 0x210E14)
        case .classic: Color(duetHex: 0x2D130E)
        }
    }

    func composerPrompt(_ prompt: String) -> Text? {
        Text(verbatim: prompt).foregroundStyle(muted)
    }

    /// Gold is a mark. The matching text ink is darker on cream paper.
    var warningMark: Color {
        theme == .additional ? Color(duetHex: 0xD9A13B) : warn
    }

    static let unboundDay = unbound(dark: false)
    static let unboundNight = unbound(dark: true)

    private static func unbound(dark: Bool) -> DuetPalette {
        func tone(_ day: UInt32, _ night: UInt32) -> Color {
            Color(duetHex: dark ? night : day)
        }
        return DuetPalette(
            background: tone(0xF9F9F7, 0x0C0C0C),
            sidebar: tone(0xF2F1ED, 0x121212),
            surface: tone(0xFFFFFF, 0x212121),
            subtle: tone(0xF0EFEB, 0x282828),
            hover: tone(0xE8E6E0, 0x343434),
            border: tone(0xE5E3DC, 0x414141),
            ink: tone(0x1F1E1C, 0xF4F3F1),
            muted: tone(0x5F5D57, 0xC3C1BE),
            faint: tone(0x6B6962, 0xA6A4A0),
            accent: tone(0xA73F1A, 0xED906A),
            accentSoft: tone(0xEDEDEB, 0x343330),
            accentInk: tone(0x1F1E1C, 0xF4F3F1),
            primaryButtonBackground: tone(0x1A1918, 0xF4F3F1),
            primaryButtonForeground: tone(0xFFFFFF, 0x1A1918),
            ok: tone(0x1C6445, 0x87CA7E),
            warn: tone(0x984117, 0xECB455),
            highlight: tone(0xFFE6D7, 0x503224),
            info: tone(0x2E4B9F, 0x9EC1FF),
            assistantBubble: tone(0xF0EFEB, 0x222222),
            userBubble: tone(0xFBE5D9, 0x4B1F0B),
            userBubbleInk: tone(0x411E12, 0xFFF1E9),
            channelTints: (dark ? DuetPalette.dark : .light).channelTints,
            theme: .unbound
        )
    }

    private static func additional(dark: Bool) -> DuetPalette {
        func tone(_ day: UInt32, _ night: UInt32) -> Color {
            Color(duetHex: dark ? night : day)
        }
        let cream = Color(duetHex: 0xFFF8EB)
        let cocoa = Color(duetHex: 0x311D1E)
        let candy = Color(duetHex: 0xEF4F98)
        let deep = Color(duetHex: 0xAD1557)
        return DuetPalette(
            background: dark ? Color(duetHex: 0x29191B) : cream,
            sidebar: tone(0xF7E9D8, 0x221416),
            surface: tone(0xFFFDF6, 0x362224),
            subtle: tone(0xF6E5D5, 0x452E30),
            hover: tone(0xF1DECB, 0x4E3536),
            border: tone(0xE7D4BE, 0x563C3A),
            ink: dark ? cream : cocoa,
            muted: tone(0x684B40, 0xE1CBBB),
            faint: tone(0x795D50, 0xCAB4A6),
            accent: candy,
            accentSoft: tone(0xFFE0EC, 0x55233B),
            accentInk: tone(0x98104C, 0xFF9FC7),
            primaryButtonBackground: dark ? candy : deep,
            primaryButtonForeground: dark ? Color(duetHex: 0x210E14) : cream,
            ok: tone(0x216343, 0x86DFAD),
            warn: tone(0x805100, 0xD9A13B),
            highlight: tone(0xFFEABC, 0x513719),
            info: tone(0x334BA7, 0xABBFFF),
            assistantBubble: tone(0xF7E9D8, 0x3E2829),
            userBubble: deep,
            userBubbleInk: cream,
            // A channel keeps the owner’s chosen identity in the sidebar.
            channelTints: (dark ? DuetPalette.dark : .light).channelTints,
            theme: .additional
        )
    }
}

extension View {
    /// The second silhouette gives owner messages a crisp lower edge without
    /// shadowing the text, reactions or the rest of a selected message.
    @ViewBuilder
    func duetOwnerShadow(_ palette: DuetPalette, isOwner: Bool, depth: CGFloat = 3) -> some View {
        if isOwner && palette.theme == .additional {
            background {
                RoundedRectangle(cornerRadius: 23, style: .continuous)
                    .fill(Color(duetHex: 0x5E0D34))
                    .offset(y: depth)
            }
            .padding(.bottom, depth)
        } else {
            self
        }
    }
}

struct DuetVisualThemePicker: View {
    @AppStorage("duet.visualTheme") private var theme: DuetVisualTheme = .unbound
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    private var compact: Bool { widthClass == .compact }
    #else
    private let compact = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("App style")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.muted)
                .padding(.leading, 16)
                .accessibilityAddTraits(.isHeader)
            let layout = typeSize.isAccessibilitySize || compact
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                ForEach(DuetVisualTheme.allCases) { option in
                    let selected = theme == option
                    Button { theme = option } label: {
                        let swatch = compact && !typeSize.isAccessibilitySize
                        let tile = swatch ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                        tile {
                            preview(DuetPalette.resolved(for: scheme, theme: option))
                                .frame(width: swatch ? 118 : nil)
                            HStack(spacing: 7) {
                                Text(option.title)
                                    .font(.subheadline.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(palette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? palette.accentInk : palette.faint)
                            }
                            .padding(12)
                        }
                        .background(palette.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(selected ? palette.accentInk : palette.border, lineWidth: selected ? 2 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("theme.\(option.rawValue)")
                }
            }
        }
    }

    private func preview(_ colors: DuetPalette) -> some View {
        VStack(spacing: 7) {
            Capsule().fill(colors.userBubble)
                .overlay { Capsule().fill(colors.userBubbleInk).frame(width: 41, height: 2) }
                .frame(width: 61, height: 15)
                .duetOwnerShadow(colors, isOwner: true, depth: 2)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Capsule().fill(colors.assistantBubble)
                .overlay { Capsule().fill(colors.muted).frame(width: 59, height: 2) }
                .frame(width: 79, height: 15)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(height: 68)
        .background(colors.background)
        .accessibilityHidden(true)
    }
}
