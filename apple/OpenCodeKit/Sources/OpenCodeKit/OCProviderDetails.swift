import SwiftUI

struct OCProviderIcon: View {
    let id: String
    let name: String
    let guide: OCProviderGuide?
    let verified: Bool
    var size: CGFloat = 40

    @Environment(\.duetPalette) private var palette

    var body: some View {
        if verified, OCProviderGuide.providerMarks.contains(id) {
            let shape = RoundedRectangle(cornerRadius: size * 0.32)
            Image("provider-" + id, bundle: .module)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size * 0.62, height: size * 0.62)
                .frame(width: size, height: size)
                .foregroundStyle(palette.ink)
                .background(palette.surface, in: shape)
                .overlay(shape.strokeBorder(palette.border))
                .accessibilityHidden(true)
        } else if verified, let logo = OCProviderGuide.logo(for: id) {
            ConnectionLogo(service: logo, title: name, size: size)
        } else if let guide {
            Image(systemName: guide.kind.symbol)
                .font(.system(size: size * 0.43, weight: .medium))
                .foregroundStyle(palette.accentInk)
                .frame(width: size, height: size)
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: size * 0.32))
                .accessibilityHidden(true)
        } else {
            ConnectionLogo(service: nil, title: name, size: size)
        }
    }
}

struct OCProviderHeader: View {
    let entry: OCProviderEntry
    let guide: OCProviderGuide?
    let authenticating: Bool

    @Environment(\.duetPalette) private var palette

    private var addressLine: String? {
        let line = [entry.webAddress, entry.keyPrefixNote].compactMap { $0 }.joined(separator: " · ")
        return line.isEmpty ? nil : line
    }

    var body: some View {
        VStack(spacing: 10) {
            OCProviderIcon(id: entry.id, name: entry.name, guide: guide, verified: guide != nil, size: 58)
            VStack(spacing: 4) {
                Text(verbatim: entry.name)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if !authenticating {
                    Label {
                        Text(verbatim: entry.connectionSummary)
                    } icon: {
                        if entry.needsAttention || entry.keyRejected { Image(systemName: "exclamationmark.circle") }
                        else if entry.hasVerifiedConnection { Image(systemName: "checkmark.circle.fill") }
                    }
                    .font(.subheadline)
                    .foregroundStyle(entry.needsAttention || entry.keyRejected ? palette.warn : entry.hasVerifiedConnection ? palette.ok : palette.muted)
                }
                if let line = addressLine {
                    Text(verbatim: line)
                        .font(.footnote)
                        .foregroundStyle(entry.keyPrefixNote == nil ? palette.muted : palette.warn)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

struct OCProviderDetails: View {
    let facts: OCProviderFacts?
    let failed: Bool
    let retry: () -> Void

    @Environment(\.duetPalette) private var palette
    @State private var modelLimit = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let guide = facts?.guide {
                VStack(alignment: .leading, spacing: 9) {
                    Text("About this provider")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Text(verbatim: guide.summary).font(.callout)
                    if let access = guide.access {
                        Text(verbatim: access).font(.footnote)
                    }
                    Link(destination: guide.documentation) {
                        Label("Provider documentation", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                    .foregroundStyle(palette.accentInk)
                }
            }
            VStack(alignment: .leading, spacing: 9) {
                Text("Chat models")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                modelList
            }
            if facts?.guide == nil, let url = URL(string: "https://opencode.ai/docs/providers/") {
                Link(destination: url) {
                    Label("OpenCode provider setup", systemImage: "arrow.up.right.square")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                .foregroundStyle(palette.accentInk)
            }
        }
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .duetCard(cornerRadius: 16)
    }

    @ViewBuilder private var modelList: some View {
        if let facts {
            if facts.models.isEmpty {
                Text("OpenCode currently lists no enabled chat models for this provider in this workspace.")
                    .font(.callout).foregroundStyle(palette.muted)
            } else {
                DisclosureGroup {
                    ForEach(facts.models.prefix(modelLimit)) { model in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(verbatim: model.option.name).foregroundStyle(palette.ink)
                            Spacer(minLength: 4)
                            if let label = model.label {
                                Text(verbatim: label).foregroundStyle(palette.muted)
                            }
                        }
                        .font(.subheadline)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                    }
                    if facts.models.count > modelLimit {
                        Button("Show more models") { modelLimit += 8 }
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.accentInk)
                    }
                } label: {
                    Text("\(facts.models.count) available in this workspace")
                        .font(.callout).foregroundStyle(palette.muted)
                }
                .tint(palette.accentInk)
            }
        } else if failed {
            Text("Couldn’t check this workspace’s models.").font(.callout).foregroundStyle(palette.muted)
            Button("Check again", systemImage: "arrow.clockwise", action: retry)
                .buttonStyle(OCConnectionActionStyle())
        } else {
            ProgressView("Checking available models…").controlSize(.small)
        }
    }
}
