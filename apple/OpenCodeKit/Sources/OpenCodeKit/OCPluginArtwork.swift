import SwiftUI

struct OCPluginArtwork: Decodable, Equatable, Sendable {
    let symbol, detail: String
    let colors: Colors

    enum Colors: String, Decodable, Sendable {
        case azure, lilac, seaGlass, leafy, coral, ochre, rose, slate

        var tints: (light: Color, dark: Color) {
            switch self {
            case .azure: (Color(duetHex: 0x214C93), Color(duetHex: 0xA5C6FF))
            case .lilac: (Color(duetHex: 0x6534A1), Color(duetHex: 0xD7B4FC))
            case .seaGlass: (Color(duetHex: 0x05675E), Color(duetHex: 0x87E4D1))
            case .leafy: (Color(duetHex: 0x2A622F), Color(duetHex: 0xB4E6A5))
            case .coral: (Color(duetHex: 0x96442E), Color(duetHex: 0xFFB7A2))
            case .ochre: (Color(duetHex: 0x80510D), Color(duetHex: 0xFFD289))
            case .rose: (Color(duetHex: 0x9C3660), Color(duetHex: 0xFFAFCB))
            case .slate: (Color(duetHex: 0x41536C), Color(duetHex: 0xBCCFE8))
            }
        }
    }

    func tint(for scheme: ColorScheme) -> Color {
        scheme == .dark ? colors.tints.dark : colors.tints.light
    }
}

struct OCPluginMark: View {
    let title: String
    var logo: String?
    let artwork: OCPluginArtwork?
    let size: CGFloat
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tint = artwork?.tint(for: scheme) ?? palette.accentInk
        let shape = RoundedRectangle(cornerRadius: size * 0.28)
        Group {
            if ConnectionLogo.asset(for: logo) != nil {
                ConnectionLogo(service: logo, title: title, size: size)
            } else {
                Image(systemName: artwork?.symbol ?? "shippingbox")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
                    .background {
                        shape.fill(palette.surface)
                            .overlay(shape.fill(tint.opacity(scheme == .dark ? 0.17 : 0.09)))
                    }
                    .overlay(shape.strokeBorder(tint.opacity(0.19), lineWidth: 1))
            }
        }
        .accessibilityHidden(true)
    }
}

struct OCPluginIllustration: View {
    let title: String
    var logo: String?
    let artwork: OCPluginArtwork?
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tint = artwork?.tint(for: scheme) ?? palette.accentInk
        let shape = RoundedRectangle(cornerRadius: 18)
        ZStack {
            shape.fill(
                LinearGradient(colors: [tint.opacity(0.20), tint.opacity(0.06)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            ForEach([116.0, 161.0, 206.0], id: \.self) { width in
                Ellipse()
                    .strokeBorder(tint.opacity(0.16), lineWidth: 1)
                    .frame(width: width, height: width * 0.37)
                    .rotationEffect(.degrees(-19))
            }
            OCPluginMark(title: title, logo: logo, artwork: artwork, size: 65)
                .shadow(color: tint.opacity(0.14), radius: 10, y: 4)
            if let artwork {
                Image(systemName: artwork.detail)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 27, height: 27)
                    .background(palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(tint.opacity(0.20), lineWidth: 1))
                    .offset(x: 36, y: 22)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 110)
        .clipShape(shape)
        .overlay(shape.strokeBorder(tint.opacity(0.14), lineWidth: 1))
        .accessibilityHidden(true)
    }
}
