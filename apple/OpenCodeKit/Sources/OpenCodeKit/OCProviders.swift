import SwiftUI

extension OCProviderEntry {
    var hasReadyConnection: Bool {
        if hasLocalModels, integration?.needsSignIn != true { return true }
        guard available, let integration, !integration.needsSignIn else { return false }
        let ready = integration.connections.filter { !$0.needsSignIn }
        guard !ready.isEmpty else { return false }
        if let active = integration.connections.first, !active.needsSignIn, active.kind == "key" {
            return keyCheck != .refused
        }
        return true
    }

    /// A ready key counts as connected only after the provider accepted it.
    var hasVerifiedConnection: Bool {
        hasReadyConnection && (activeKeyConnection == nil || keyCheck == .accepted)
    }

    var keyRejected: Bool {
        activeKeyConnection != nil && keyCheck == .refused
    }

    var directoryStatus: String {
        if hasReadyConnection, integration?.connections.first?.needsSignIn == true { return "Connected" }
        return status
    }

    var needsAttention: Bool {
        integration?.needsSignIn == true || integration?.connections.contains(where: \.needsSignIn) == true
    }

    var connectionSummary: String {
        if activeKeyConnection != nil {
            switch keyCheck {
            case .accepted:
                if hasReadyConnection { return needsAttention ? "Connected · Another account needs sign-in" : "Connected" }
            case .checking:
                return "Checking API key…"
            case .refused:
                return "API key not accepted"
            case .inconclusive, .unchecked:
                return "API key saved"
            }
        }
        if hasReadyConnection {
            if needsAttention { return "Connected · Another account needs sign-in" }
            return directoryStatus == "Signed in" ? "Connected" : "Connected · " + directoryStatus
        }
        if integration?.needsSignIn == false, integration?.connections.contains(where: { !$0.needsSignIn }) == true,
           !available { return "Account saved · Models unavailable" }
        if available && (integration == nil || directoryStatus == "Ready") { return "Available on this server" }
        return directoryStatus
    }

    var accessSummary: String {
        if OCProviderName.isLocal(id) { return "Runs on your own computer" }
        let kinds = Set(integration?.methods.map(\.kind) ?? [])
        let options = [
            (OCAuthMethod.Kind.oauth, "Browser sign-in"),
            (.key, "API key"),
            (.external, "Host authentication")
        ].filter { kinds.contains($0.0) }.map(\.1)
        if !options.isEmpty { return options.joined(separator: " · ") }
        return integration == nil ? "Uses this workspace’s model configuration" : "Managed on OpenCode host"
    }

    func matches(_ query: String) -> Bool {
        let labels = [name, id, directoryStatus, connectionSummary] + (integration?.methods.map(\.name) ?? [])
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            labels.contains { $0.localizedStandardContains(term) }
        }
    }
}

struct OCProviderResults {
    let entries: [OCProviderEntry]
    let query: String
    let connectedOnly: Bool

    var matches: [OCProviderEntry] {
        // Preserve OpenCode’s order within each group, even when searching.
        let found = entries.filter { $0.isModelAccount && $0.matches(query) }
        let ready = found.filter(\.hasReadyConnection)
        if connectedOnly { return ready }
        let rest = found.filter { !$0.hasReadyConnection }
        let attention = rest.filter(\.needsAttention)
        let remaining = rest.filter { !$0.needsAttention }
        return ready + attention + remaining.filter(\.installed) + remaining.filter { !$0.installed }
    }

    func page(expanded: Bool) -> (rows: ArraySlice<OCProviderEntry>, showsMore: Bool) {
        let all = matches
        let rows = visible(in: all, expanded: expanded)
        return (rows, !expanded && rows.count < all.count)
    }

    func visible(expanded: Bool) -> ArraySlice<OCProviderEntry> {
        visible(in: matches, expanded: expanded)
    }

    private func visible(in rows: [OCProviderEntry], expanded: Bool) -> ArraySlice<OCProviderEntry> {
        guard query.isEmpty, !connectedOnly, !expanded else { return rows[...] }
        return rows.prefix(max(6, rows.prefix(while: \.hasReadyConnection).count))
    }

    var showsMore: Bool {
        let all = matches
        return visible(in: all, expanded: false).count < all.count
    }
}

struct OCProviders: View {
    let query: String
    let installedOnly: Bool
    let columns: [GridItem]
    let result: OCInventoryResult<[OCProviderEntry]>
    let refresh: () -> Void
    let open: (OCProviderEntry) -> Void

    @Environment(\.duetPalette) private var palette
    @State private var expanded = false

    private var results: OCProviderResults {
        .init(entries: result.value ?? [], query: query, connectedOnly: installedOnly)
    }

    var body: some View {
        let page = results.page(expanded: expanded)
        let rows = page.rows
        VStack(alignment: .leading, spacing: 8) {
            if !rows.isEmpty || query.isEmpty || result.value == nil {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("Model providers").font(.headline).foregroundStyle(palette.ink)
                    let count = rows.prefix(while: \.hasReadyConnection).count
                    if count > 0 {
                        Text("\(count) connected").font(.subheadline).foregroundStyle(palette.muted)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            switch result {
            case .failed:
                Button("Retry checking providers", systemImage: "arrow.clockwise", action: refresh)
                    .buttonStyle(OCConnectionActionStyle())
            case .unavailable:
                Text("OpenCode’s provider directory is unavailable.").font(.footnote).foregroundStyle(palette.muted)
            case .loading:
                ProgressView("Loading providers…").controlSize(.small)
            case .available:
                if !rows.isEmpty {
                    providerGrid(rows)
                    if page.showsMore {
                        Button("Show more") { expanded = true }
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.muted)
                            .frame(minHeight: 44)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("opencode.providers.show-more")
                    }
                } else if query.isEmpty {
                    Text(installedOnly ? "No provider accounts connected." : "No providers listed by OpenCode.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            }
        }
    }

    private func providerGrid(_ rows: ArraySlice<OCProviderEntry>) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 0) {
            ForEach(rows) { entry in
                Button { open(entry) } label: { row(entry) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("opencode.provider.\(entry.id)")
            }
        }
    }

    private func row(_ entry: OCProviderEntry) -> some View {
        let guide = OCProviderGuide.candidate(for: entry)
        return VStack(spacing: 0) {
            HStack(spacing: 11) {
                OCProviderIcon(id: entry.id, name: entry.name, guide: guide, verified: false)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.name).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                    Text(verbatim: entry.connectionSummary)
                        .font(.subheadline)
                        .foregroundStyle(entry.needsAttention || entry.keyRejected ? palette.warn : entry.hasVerifiedConnection ? palette.ok : palette.muted)
                    if !entry.hasReadyConnection && entry.integration?.methods.contains(where: \.isClaudeAgent) == true {
                        Text("Requires Claude Code 2.1.248 or later on the OpenCode computer.")
                            .font(.footnote).foregroundStyle(palette.muted)
                    } else {
                        Text(verbatim: entry.accessSummary).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                Spacer(minLength: 4)
                if entry.hasVerifiedConnection {
                    Image(systemName: "checkmark")
                        .foregroundStyle(palette.ok)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.faint)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44, alignment: .top)
            .multilineTextAlignment(.leading)
            .padding(.vertical, 8)
            Divider().overlay(palette.border).padding(.leading, 51)
        }
        .contentShape(Rectangle())
    }
}
