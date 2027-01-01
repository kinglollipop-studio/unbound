import SwiftUI

/// The small block that stands for a long paste.
struct OCPastedBlock: View {
    let paste: OCPastedText
    var sent = false
    var remove: (() -> Void)?
    let open: () -> Void
    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .footnote) private var scale: CGFloat = 1

    var body: some View {
        let size = paste.size
        let opening = paste.opening
        let ink = sent ? palette.userBubbleInk : palette.ink
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let border = sent ? ink.opacity(palette.nightInk ? 0.12 : 0.05) : palette.border
        let block = Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: opening).font(.footnote).lineLimit(3)
                    .padding(.trailing, remove == nil ? 0 : 10)
                Spacer(minLength: 0)
                if sent {
                    sentFooter(size)
                } else {
                    Text(verbatim: size).font(.caption.weight(.semibold)).foregroundStyle(palette.muted).lineLimit(1)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(width: 132 * min(scale, 1.8), height: 100 * min(scale, 1.8), alignment: .topLeading)
            .background(sent ? palette.userBubble : palette.subtle, in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 0.7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(ink)
        .accessibilityLabel(Text("Pasted text, \(size)"))
        .accessibilityValue(Text(verbatim: opening))
        .accessibilityHint("Shows all of it")
        .accessibilityIdentifier("pasted.block")
        if let remove {
            block.ocCornerRemove(Text("Remove pasted text, \(size)"), identifier: "pasted.remove", action: remove)
        } else {
            block
        }
    }

    private func sentFooter(_ size: String) -> some View {
        let count = Text(verbatim: size).font(.caption.weight(.semibold))
            .foregroundStyle(palette.userBubbleInk.opacity(palette.nightInk ? 0.76 : 0.7))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                count.fixedSize()
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            count.fixedSize(horizontal: false, vertical: true)
        }
        .layoutPriority(1)
    }
}

/// The pastes of a sent message, side by side, with more rows when they don't fit.
struct OCSentPastes<Actions: View>: View {
    let pastes: [OCPastedText]
    let open: (OCPastedText) -> Void
    var swipeReply: (OCPastedText) -> (() -> Bool)? = { _ in nil }
    @ViewBuilder let actions: (OCPastedText) -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            rows(of: max(1, pastes.count))
            rows(of: 2)
            rows(of: 1)
        }
    }

    private func rows(of count: Int) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(Array(stride(from: 0, to: pastes.count, by: count)), id: \.self) { first in
                HStack(spacing: 8) {
                    ForEach(first..<min(first + count, pastes.count), id: \.self) { index in
                        OCPastedBlock(paste: pastes[index], sent: true) { open(pastes[index]) }.contextMenu { actions(pastes[index]) }
                            #if os(iOS)
                            .modifier(OCReplySwipeBubble(reply: swipeReply(pastes[index])))
                            #endif
                    }
                }
            }
        }
    }
}

/// A paste to show in full. The actions belong to one that is still in the message box.
struct OCOpenedPaste {
    let text: OCPastedText
    var insert: (() -> Void)?
    var remove: (() -> Void)?
}

/// All of a pasted text.
struct OCPastedTextView: View {
    let paste: OCPastedText
    var insert: (() -> Void)?
    var remove: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @State private var parts: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Pasted text").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(verbatim: paste.size).font(.subheadline).foregroundStyle(palette.muted)
                }
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.body.weight(.medium)).ocIconSize()
                        .frame(width: 44, height: 44)
                        .background(palette.surface, in: Circle())
                        .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.7))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close").accessibilityIdentifier("pasted.close")
            }
            .padding(.leading, 20).padding(.trailing, 14).padding(.top, 18).padding(.bottom, 8)
            ScrollView {
                // A paste can be thousands of lines, so only the part on screen is laid out.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Text(verbatim: part).font(.body).lineSpacing(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 6)
            }
            .accessibilityIdentifier("pasted.text")
            Divider()
            // Large text puts the buttons below each other instead of cutting their names.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions(whole: true) }
                VStack(spacing: 10) { actions(whole: false) }
            }
            // The text above gives way, so a name on two lines keeps its height.
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .foregroundStyle(palette.ink)
        .background(palette.background)
        .task(id: paste.text) { parts = Self.parts(paste.text) }
        #if os(macOS)
        .frame(width: 600, height: 580)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    @ViewBuilder private func actions(whole: Bool) -> some View {
        if let insert { action("Put in message", "pasted.insert", whole: whole) { insert(); dismiss() } }
        if let remove { action("Remove", "pasted.remove.opened", ink: .red, whole: whole) { remove(); dismiss() } }
        if insert == nil, remove == nil {
            action("Copy", "pasted.copy", whole: whole) { copyOCTranscriptText(paste.text); dismiss() }
        }
    }

    /// `whole` keeps the name on one line at its full width, so two that don't fit side by side are noticed.
    private func action(_ title: LocalizedStringKey, _ id: String, ink: Color? = nil, whole: Bool,
                        _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).font(.body.weight(.semibold)).foregroundStyle(ink ?? palette.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: whole, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(palette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    /// Groups of lines short enough to lay out one at a time.
    nonisolated static func parts(_ text: String) -> [String] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return stride(from: 0, to: lines.count, by: 40).map { start in
            lines[start..<min(start + 40, lines.count)].joined(separator: "\n")
        }
    }
}
