import SwiftUI

enum OCSkillDiscovery: Equatable, Sendable {
    case discoverable
    case manualOnly
    case missingDescription

    init(autoinvoke: Bool?, hasDescription: Bool) {
        self = if autoinvoke == false { .manualOnly } else if hasDescription { .discoverable } else { .missingDescription }
    }

    var title: String {
        switch self {
        case .discoverable: "Used when it fits"
        case .manualOnly: "Only when asked for"
        case .missingDescription: "No description"
        }
    }

    var symbol: String {
        switch self {
        case .discoverable: "sparkle.magnifyingglass"
        case .manualOnly: "hand.tap"
        case .missingDescription: "text.badge.minus"
        }
    }

    var explanation: String {
        switch self {
        case .discoverable:
            "The agent knows about this skill and uses it when it fits the work."
        case .manualOnly:
            "The agent isn’t told about this skill. It’s used when you or another skill asks for it."
        case .missingDescription:
            "Without a description, the agent can’t tell when this skill fits. You can still use it yourself."
        }
    }
}

struct OCSkillAccessSection: View {
    let editor: OCSkillAccessEditor

    @State private var snapshot: OCSkillAccessEditor.Snapshot?
    @State private var selection = OCSkillAccess.inherit
    @State private var issue: String?
    @State private var working = true

    var body: some View {
        Section {
            if let snapshot {
                Picker("Agent can use it", selection: $selection) {
                    ForEach(snapshot.choices) { choice in
                        Label(choice.title, systemImage: choice.symbol).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("opencode.skill-access.rule")
                .disabled(working)
                .onChange(of: selection) { _, chosen in
                    guard chosen != snapshot.access else { return }
                    Task { await save(snapshot) }
                }
                if snapshot.shadowed {
                    Text("Another setting on this server decides this for the skill, so it can’t be changed here.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !snapshot.mayAsk && snapshot.access != .ask {
                    Text("“Ask me first” isn’t offered because a setting on this server may block this skill.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if working {
                ProgressView(snapshot == nil ? "Loading" : "Saving")
            }
            if let issue {
                Label(issue, systemImage: "info.circle").foregroundStyle(.secondary)
                Button("Try again") { Task { await load() } }.disabled(working)
            }
        } footer: {
            Text("For this project. You can always use the skill yourself.")
        }
        // Scrolling back to this section must not read again over a change being saved.
        .task { if snapshot == nil { await load() } }
    }

    private func load() async {
        working = true
        issue = nil
        defer { working = false }
        do {
            let current = try await editor.load()
            try Task.checkCancellation()
            snapshot = current
            selection = current.access
        } catch {
            guard !Task.isCancelled else { return }
            snapshot = nil
            issue = OCServerSelection.explain(error)
        }
    }

    private func save(_ snapshot: OCSkillAccessEditor.Snapshot) async {
        guard !working else { return }
        working = true
        issue = nil
        defer { working = false }
        do {
            try await editor.save(selection, from: snapshot)
            await load()
        } catch {
            guard !Task.isCancelled else { return }
            self.snapshot = nil
            issue = (error as? OCConfigurationPending)?.errorDescription ?? OCServerSelection.explain(error)
        }
    }
}
