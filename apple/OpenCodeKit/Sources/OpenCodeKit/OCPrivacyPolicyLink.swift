import Foundation
import SwiftUI

enum OCPrivacyPolicy {
    static let url = URL(string: "https://kinglollipop.com/unbound/privacy/")!
}

/// A quiet native link to the public Privacy Policy. Footer placement is for
/// the first screen and unpaired fallback; settingsRow matches an About row.
struct OCPrivacyPolicyLink: View {
    enum Placement {
        case footer, settingsRow
    }

    var placement: Placement = .footer
    var identifier: String? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Link(destination: OCPrivacyPolicy.url) {
            label
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: String(localized: "Privacy Policy")))
        .accessibilityHint(Text(verbatim: String(localized: "Opens in your browser")))
        .accessibilityIdentifier(resolvedIdentifier)
    }

    @ViewBuilder private var label: some View {
        switch placement {
        case .footer:
            HStack(spacing: 4) {
                Text(verbatim: String(localized: "Privacy Policy"))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(palette.accentInk)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
            .contentShape(Rectangle())
        case .settingsRow:
            HStack(spacing: 10) {
                Text(verbatim: String(localized: "Privacy Policy"))
                    .font(.body)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(palette.accentInk)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 50)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
    }

    private var resolvedIdentifier: String {
        if let identifier { return identifier }
        switch placement {
        case .footer: return "privacy.policy"
        case .settingsRow: return "settings.about.privacy"
        }
    }
}
