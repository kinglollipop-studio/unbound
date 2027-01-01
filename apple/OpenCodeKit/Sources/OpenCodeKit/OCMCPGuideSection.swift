import SwiftUI

struct OCMCPGuideSection: View {
    let preset: OpenCodeMCPPreset
    var showsTitle = false
    let documentationIdentifier: String

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Section {
            overview
            VStack(alignment: .leading, spacing: 5) {
                Label("Try asking", systemImage: "text.bubble")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: "“\(preset.example)”")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("opencode-mcp.guide.example")
            }
            VStack(alignment: .leading, spacing: 5) {
                Label("Access", systemImage: "key")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: preset.access)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("opencode-mcp.guide.access")
            }
            if let documentation = preset.documentation {
                Link(destination: documentation) {
                    Label("Documentation", systemImage: "arrow.up.right.square")
                }
                .accessibilityIdentifier(documentationIdentifier)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private var overview: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            ConnectionLogo(service: preset.id, title: preset.title, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                if showsTitle {
                    Text(verbatim: preset.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(verbatim: preset.overview)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("opencode-mcp.guide.\(preset.id)")
            }
        }
        .padding(.vertical, 4)
    }
}
