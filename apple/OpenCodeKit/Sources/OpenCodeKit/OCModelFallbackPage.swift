import SwiftUI

/// A model and the one that takes over from it.
struct OCModelFallbackPage: View {
    struct Choice {
        let value: String
        var detail: String?
        var warning: String?
        let picker: OCModelChoiceSheet?
    }

    private enum Picking: String, Identifiable {
        case model, fallback
        var id: Self { self }
    }

    let title: String
    let model: Choice
    let fallback: Choice
    let notes: [String]
    let saving: Bool
    let error: String?
    var retry: (() -> Void)?
    var context: AnyView?
    var modelSaved: UUID?

    @Environment(\.duetPalette) private var palette
    @State private var picking: Picking?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                VStack(alignment: .leading, spacing: 9) {
                    VStack(spacing: 0) {
                        row("Model", icon: "cpu", choice: model, opens: .model)
                        Divider().overlay(palette.border).padding(.horizontal, 14)
                        row("Backup model", icon: "arrow.left.arrow.right", choice: fallback, opens: .fallback)
                    }
                    .duetCard(cornerRadius: 16)
                    ForEach(notes, id: \.self) { note in
                        Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                    }
                }
                if let context { context.padding(.horizontal, 14) }
                if let error { OCSettingsProblem(text: error, retry: retry).accessibilityIdentifier("models.fallback.error") }
            }
            .disabled(saving)
            .padding(16)
            .frame(maxWidth: 650).frame(maxWidth: .infinity)
        }
        .foregroundStyle(palette.ink)
        .background(palette.background)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if saving {
                ToolbarItem(placement: .automatic) { ProgressView().controlSize(.small) }
            }
        }
        .navigationDestination(item: $picking) { choice in
            if let picker = (choice == .model ? model : fallback).picker { picker.ocEscapeGoesBack().ocTracksSubpage() }
        }
        .onChange(of: modelSaved) { _, _ in if picking == .model { picking = nil } }
        .onChange(of: fallback.picker != nil) { _, available in
            // A failed read or a plugin downgrade belongs on the summary, not a blank picker.
            if !available, picking == .fallback { picking = nil }
        }
    }

    private func row(_ title: LocalizedStringKey, icon: String, choice: Choice, opens: Picking) -> some View {
        Button { picking = opens } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.body).ocIconSize().foregroundStyle(palette.accentInk)
                    .frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(verbatim: choice.value).font(.callout).foregroundStyle(palette.accentInk)
                    if let warning = choice.warning {
                        Text(verbatim: warning).font(.caption).foregroundStyle(palette.warn)
                    }
                    if let detail = choice.detail {
                        Text(verbatim: detail).font(.caption).foregroundStyle(palette.muted)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if choice.picker != nil {
                    Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                        .accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14).padding(.vertical, 11)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(choice.picker == nil)
        .accessibilityLabel(Text(title))
        .accessibilityValue([choice.value, choice.warning, choice.detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("models.fallback." + opens.rawValue)
    }
}
