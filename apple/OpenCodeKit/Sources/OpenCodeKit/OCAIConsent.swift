import Foundation
import SwiftUI

/// The permission a person gives before their OpenCode server sends anything
/// to an AI service. Only names reported by that server are ever shown.
enum OCAIConsent {
    static let statement = String(localized: "Your server sends your messages, files and recordings to the AI services set up on it.")
    static let buttonTitle = String(localized: "Allow and connect")

    /// Names of model providers the server reports as ready to use.
    static func serviceNames(from entries: [OCProviderEntry]) -> [String] {
        normalized(entries.filter { $0.isModelAccount && $0.hasReadyConnection }.map(\.name))
    }

    /// Trim, discard empty names, and keep one copy of each case-insensitive name.
    static func normalized(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.compactMap { raw in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
    }

    static func serviceLine(_ names: [String]) -> String? {
        let unique = normalized(names)
        guard !unique.isEmpty else { return nil }
        return String(localized: "AI services on this server: \(ListFormatter.localizedString(byJoining: unique)).")
    }
}

/// The exact disclosure and the names the server reported, if already known.
struct OCAIConsentNotice: View {
    var serviceNames: [String] = []
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: OCAIConsent.statement)
                .font(.footnote)
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ai.consent.statement")
            if let line = OCAIConsent.serviceLine(serviceNames) {
                Text(verbatim: line)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ai.consent.services")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Only the server-reported names, for a step after pairing.
struct OCAIConsentServices: View {
    let serviceNames: [String]
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let line = OCAIConsent.serviceLine(serviceNames) {
            Text(verbatim: line)
                .font(.footnote.weight(.medium))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ai.consent.services")
        }
    }
}
