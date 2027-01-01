import Foundation
import SwiftUI

/// Single swappable color token block for Unbound.
/// Retain the original surfaces, with legible text on both resting and selected rows.
/// Reserve accent and the channel tints for fills and symbols. Use accentInk for text.
public struct DuetPalette: Sendable, Equatable {
    public let theme: DuetVisualTheme
    public let background: Color
    public let sidebar: Color
    public let surface: Color
    public let subtle: Color
    public let hover: Color
    public let border: Color
    public let ink: Color
    public let muted: Color
    public let faint: Color
    public let accent: Color
    public let accentSoft: Color
    public let accentInk: Color
    public let primaryButtonBackground: Color
    public let primaryButtonForeground: Color
    public let ok: Color
    public let warn: Color
    public let highlight: Color
    /// Status blue for work in progress ("Working").
    public let info: Color
    /// Assistant chat bubble fill.
    public let assistantBubble: Color
    /// The owner's chat bubble fill and its text color.
    public let userBubble: Color
    public let userBubbleInk: Color
    /// Channel tints, keyed by the daemon's channel color names (`Channel.colors`).
    public let channelTints: [String: Color]

    public init(
        background: Color,
        sidebar: Color,
        surface: Color,
        subtle: Color,
        hover: Color,
        border: Color,
        ink: Color,
        muted: Color,
        faint: Color,
        accent: Color,
        accentSoft: Color,
        accentInk: Color,
        primaryButtonBackground: Color,
        primaryButtonForeground: Color,
        ok: Color,
        warn: Color,
        highlight: Color,
        info: Color,
        assistantBubble: Color,
        userBubble: Color,
        userBubbleInk: Color,
        channelTints: [String: Color],
        theme: DuetVisualTheme = .classic
    ) {
        self.theme = theme
        self.background = background
        self.sidebar = sidebar
        self.surface = surface
        self.subtle = subtle
        self.hover = hover
        self.border = border
        self.ink = ink
        self.muted = muted
        self.faint = faint
        self.accent = accent
        self.accentSoft = accentSoft
        self.accentInk = accentInk
        self.primaryButtonBackground = primaryButtonBackground
        self.primaryButtonForeground = primaryButtonForeground
        self.ok = ok
        self.warn = warn
        self.highlight = highlight
        self.info = info
        self.assistantBubble = assistantBubble
        self.userBubble = userBubble
        self.userBubbleInk = userBubbleInk
        self.channelTints = channelTints
    }

    /// The tint for a channel color name, or `muted` for a name the theme doesn't know.
    public func channelTint(_ name: String) -> Color {
        channelTints[name] ?? muted
    }

    /// The clear pastel behind a channel's symbol, paired with its tint.
    func channelFill(_ name: String, dark: Bool) -> Color {
        let pair = Self.channelFills[name] ?? (day: 0xE0E2E6, night: 0x33363B)
        return Color(duetHex: dark ? pair.night : pair.day)
    }

    private static let channelFills: [String: (day: UInt32, night: UInt32)] = [
        "gray": (0xE0E2E6, 0x33363B),
        "red": (0xF8D4D1, 0x4A2422),
        "orange": (0xF6D5C6, 0x4A2A1D),
        "yellow": (0xF6E4B4, 0x43340F),
        "green": (0xCDEBD3, 0x1C3D25),
        "teal": (0xC9EBE2, 0x173D34),
        "blue": (0xD3E2FB, 0x1F3157),
        "indigo": (0xDBDCF8, 0x2A2A57),
        "purple": (0xE0DAF9, 0x322A57),
        "pink": (0xF7D3E0, 0x4A2333),
    ]

    /// The desktop conversation sits on white, with neutral assistant bubbles and a warm owner tint.
    private static func lightColor(_ desktop: UInt32, mobile: UInt32) -> Color {
        #if os(macOS)
        Color(duetHex: desktop)
        #else
        Color(duetHex: mobile)
        #endif
    }

    public static let light = DuetPalette(
        background: lightColor(0xFFFFFF, mobile: 0xF8F7F4),
        sidebar: lightColor(0xEFEDEC, mobile: 0xF2F0EA),
        surface: Color(duetHex: 0xFFFFFF),
        subtle: lightColor(0xF4F4F4, mobile: 0xECEAE3),
        hover: lightColor(0xE7E6E5, mobile: 0xE3E1DA),
        border: lightColor(0xDCDCDC, mobile: 0xE2DFD7),
        ink: lightColor(0x242424, mobile: 0x1A1A18),
        muted: lightColor(0x555555, mobile: 0x55534E),
        faint: lightColor(0x626262, mobile: 0x605E58),
        accent: Color(duetHex: 0xD97757),
        accentSoft: lightColor(0xFCE0D3, mobile: 0xF7EAE4),
        accentInk: Color(duetHex: 0x9E472A),
        primaryButtonBackground: Color(duetHex: 0x141413),
        primaryButtonForeground: Color(duetHex: 0xFFFFFF),
        ok: Color(duetHex: 0x24623B),
        warn: Color(duetHex: 0x80500D),
        highlight: Color(duetHex: 0xFBE9C8),
        info: Color(duetHex: 0x2754AC),
        assistantBubble: lightColor(0xF2F2F2, mobile: 0xECEBE6),
        userBubble: lightColor(0xF8DBCC, mobile: 0xC8DFFE),
        userBubbleInk: Color(duetHex: 0x1A1A18),
        channelTints: [
            "gray": Color(duetHex: 0x5E6672),
            "red": Color(duetHex: 0xB23F3D),
            "orange": Color(duetHex: 0xB8552F),
            "yellow": Color(duetHex: 0x96690A),
            "green": Color(duetHex: 0x2C7A40),
            "teal": Color(duetHex: 0x1F7A65),
            "blue": Color(duetHex: 0x2F63C4),
            "indigo": Color(duetHex: 0x5457BE),
            "purple": Color(duetHex: 0x6A57C7),
            "pink": Color(duetHex: 0xB5446E),
        ]
    )

    /// Sampled Projects Dark Mode: near-black canvas (`#0F0F0F`), crisp white primary pills (`#F3F3F1`),
    /// and warm espresso-terracotta owner chat bubbles (`#3B261E`).
    public static let dark = DuetPalette(
        background: Color(duetHex: 0x0F0F0F),
        sidebar: Color(duetHex: 0x161616),
        surface: Color(duetHex: 0x1E1E1E),
        subtle: Color(duetHex: 0x262626),
        hover: Color(duetHex: 0x2C2C2C),
        border: Color(duetHex: 0x2E2E2E),
        ink: Color(duetHex: 0xF3F3F1),
        muted: Color(duetHex: 0xBDBBB6),
        faint: Color(duetHex: 0xA5A29E),
        accent: Color(duetHex: 0xD97757),
        accentSoft: Color(duetHex: 0x3A241C),
        accentInk: Color(duetHex: 0xF2A78D),
        primaryButtonBackground: Color(duetHex: 0xF3F3F1),
        primaryButtonForeground: Color(duetHex: 0x111111),
        ok: Color(duetHex: 0x4ADE80),
        warn: Color(duetHex: 0xF59E0B),
        highlight: Color(duetHex: 0x3E3019),
        info: Color(duetHex: 0x83AFFF),
        assistantBubble: Color(duetHex: 0x1F1F1F),
        userBubble: Color(duetHex: 0x3B261E),
        userBubbleInk: Color(duetHex: 0xF5EBE6),
        channelTints: [
            "gray": Color(duetHex: 0xA5ABB5),
            "red": Color(duetHex: 0xEE8480),
            "orange": Color(duetHex: 0xE98B66),
            "yellow": Color(duetHex: 0xE6B64A),
            "green": Color(duetHex: 0x6BCB7D),
            "teal": Color(duetHex: 0x54C9AE),
            "blue": Color(duetHex: 0x7FA9FF),
            "indigo": Color(duetHex: 0x9A9BF5),
            "purple": Color(duetHex: 0xAE9FFA),
            "pink": Color(duetHex: 0xEE86AC),
        ]
    )

    public static func resolved(for scheme: ColorScheme, theme: DuetVisualTheme = .classic) -> DuetPalette {
        switch theme {
        case .unbound: scheme == .dark ? .unboundNight : .unboundDay
        case .classic: scheme == .dark ? .dark : .light
        case .additional:
            if OCBuildProfile.current.customTheme == nil {
                scheme == .dark ? .unboundNight : .unboundDay
            } else {
                scheme == .dark ? .additionalNight : .additionalDay
            }
        }
    }
}

public extension Color {
    init(duetHex hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    /// Resolves this color in sRGB and returns its 24-bit `0xRRGGBB` hex value.
    func duetResolvedHex(in environment: EnvironmentValues = EnvironmentValues()) -> UInt32 {
        let resolved = resolve(in: environment)
        let r = UInt32(max(0, min(255, Int((Double(resolved.red) * 255.0).rounded()))))
        let g = UInt32(max(0, min(255, Int((Double(resolved.green) * 255.0).rounded()))))
        let b = UInt32(max(0, min(255, Int((Double(resolved.blue) * 255.0).rounded()))))
        return (r << 16) | (g << 8) | b
    }
}

private struct DuetPaletteKey: EnvironmentKey {
    static let defaultValue: DuetPalette = .light
}

public extension EnvironmentValues {
    var duetPalette: DuetPalette {
        get { self[DuetPaletteKey.self] }
        set { self[DuetPaletteKey.self] = newValue }
    }
}

/// A single-color form of the app mark for compact secondary controls.
public struct UnboundGlyph: View {
    let size: CGFloat
    let color: Color?
    @Environment(\.duetPalette) private var palette

    public init(size: CGFloat = 18, color: Color? = nil) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        UnboundSignature(size: size, ink: color ?? palette.ink, spark: color ?? palette.ink)
            .accessibilityHidden(true)
    }
}

/// Subtle light-gray curved `╰` tree-branch connector used for sub-channels and task artifact previews.
public struct DuetTreeBranchConnector: View {
    public var width: CGFloat
    public var height: CGFloat
    public var cornerRadius: CGFloat
    public var lineWidth: CGFloat

    @Environment(\.duetPalette) private var palette

    public init(
        width: CGFloat = 14,
        height: CGFloat = 16,
        cornerRadius: CGFloat = 6,
        lineWidth: CGFloat = 1.4
    ) {
        self.width = width
        self.height = height
        self.cornerRadius = cornerRadius
        self.lineWidth = lineWidth
    }

    public var body: some View {
        Canvas { context, size in
            let x0 = lineWidth / 2 + 1
            let y0: CGFloat = 1
            let y1 = size.height - lineWidth / 2 - 1
            let x1 = size.width - 1
            let r = min(cornerRadius, min(x1 - x0, y1 - y0))

            var path = Path()
            path.move(to: CGPoint(x: x0, y: y0))
            path.addLine(to: CGPoint(x: x0, y: y1 - r))
            path.addQuadCurve(
                to: CGPoint(x: x0 + r, y: y1),
                control: CGPoint(x: x0, y: y1)
            )
            path.addLine(to: CGPoint(x: x1, y: y1))

            context.stroke(
                path,
                with: .color(palette.border),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}

public struct DuetCardModifier: ViewModifier {
    @Environment(\.duetPalette) private var palette
    public var cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = 14) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content
            .background(palette.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            )
    }
}

public extension View {
    func duetCard(cornerRadius: CGFloat = 14) -> some View {
        modifier(DuetCardModifier(cornerRadius: cornerRadius))
    }
}

public struct DuetPill: View {
    private let text: String
    private let highlighted: Bool
    private let dotColor: Color?

    @Environment(\.duetPalette) private var palette

    public init(_ text: String, highlighted: Bool = false, dotColor: Color? = nil) {
        self.text = text
        self.highlighted = highlighted
        self.dotColor = dotColor
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
            }
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(highlighted ? palette.accentInk : palette.muted)
        .background(highlighted ? palette.accentSoft : palette.subtle, in: Capsule())
    }
}

public enum DuetButtonKind: Sendable {
    case primary
    case secondary
    case ghost
}

public struct DuetButtonStyle: ButtonStyle {
    private let kind: DuetButtonKind

    public init(_ kind: DuetButtonKind) {
        self.kind = kind
    }

    public func makeBody(configuration: Configuration) -> some View {
        DuetButtonBody(configuration: configuration, kind: kind)
    }

    private struct DuetButtonBody: View {
        let configuration: Configuration
        let kind: DuetButtonKind
        @Environment(\.duetPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .foregroundStyle(foregroundColor)
                .background(backgroundColor, in: Capsule())
                .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }

        private var foregroundColor: Color {
            switch kind {
            case .primary: palette.primaryButtonForeground
            case .secondary: palette.ink
            case .ghost: palette.muted
            }
        }

        private var backgroundColor: Color {
            switch kind {
            case .primary: palette.primaryButtonBackground
            case .secondary: palette.subtle
            case .ghost: configuration.isPressed ? palette.hover : .clear
            }
        }
    }
}

/// Duet's card buttons: equal-width pills, filled for the primary action and outlined
/// for the alternative (Edit / Send, Hide / Start).
public struct DuetCardButtonStyle: ButtonStyle {
    public enum Kind: Sendable { case filled, outlined }

    private let kind: Kind

    public init(_ kind: Kind) {
        self.kind = kind
    }

    public func makeBody(configuration: Configuration) -> some View {
        CardBody(configuration: configuration, kind: kind)
    }

    private struct CardBody: View {
        let configuration: Configuration
        let kind: Kind
        @Environment(\.duetPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(kind == .filled ? palette.primaryButtonForeground : palette.ink)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(kind == .filled ? palette.primaryButtonBackground : palette.surface, in: Capsule())
                .overlay {
                    if kind == .outlined {
                        Capsule().strokeBorder(palette.border, lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
                .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
        }
    }
}

/// The rounded card Duet uses for approvals and suggestions in the chat.
public struct DuetChatCardModifier: ViewModifier {
    @Environment(\.duetPalette) private var palette

    public func body(content: Content) -> some View {
        content
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.04), radius: 6, y: 1)
    }
}

public extension View {
    func duetChatCard() -> some View {
        modifier(DuetChatCardModifier())
    }
}

/// Soft Duet-style per-channel & per-project surface tints matching `Claude Duet.app`
/// (`#assistant` soft pink, `#research`/`#recap` warm gold, `#financial` mint green,
/// `Aegis` soft teal, `General` sky blue, `Everything` warm peach).
public enum DuetChannelTint {
    public static func baseColor(for colorKey: String?, fallback: Color) -> Color {
        switch (colorKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pink", "rose", "magenta":
            Color(red: 0.89, green: 0.42, blue: 0.62)
        case "red", "crimson":
            Color(red: 0.88, green: 0.36, blue: 0.36)
        case "yellow", "amber", "gold":
            Color(red: 0.86, green: 0.64, blue: 0.22)
        case "green", "emerald":
            Color(red: 0.28, green: 0.68, blue: 0.38)
        case "teal", "mint", "cyan":
            Color(red: 0.19, green: 0.70, blue: 0.62)
        case "blue", "sky", "indigo":
            Color(red: 0.33, green: 0.57, blue: 0.90)
        case "purple", "violet":
            Color(red: 0.58, green: 0.42, blue: 0.86)
        case "orange", "peach", "terracotta", "coral":
            Color(red: 0.86, green: 0.48, blue: 0.34)
        case "gray", "slate", "neutral":
            Color(red: 0.45, green: 0.56, blue: 0.74)
        default:
            fallback
        }
    }

    public static func softPillFill(for colorKey: String?, in palette: DuetPalette, scheme: ColorScheme) -> Color {
        let base = baseColor(for: colorKey, fallback: palette.accent)
        return base.opacity(scheme == .dark ? 0.26 : 0.22)
    }

    public static func userBubbleFill(for colorKey: String?, isMain: Bool, in palette: DuetPalette, scheme: ColorScheme) -> Color {
        if isMain || palette.theme != .classic {
            return palette.userBubble
        }
        let base = baseColor(for: colorKey, fallback: palette.accent)
        return base.opacity(scheme == .dark ? 0.34 : 0.26)
    }
}
