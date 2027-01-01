import SwiftUI

/// Keeps a visitor's words visually separate from everything the owner added.
struct OCVisitorQuoteCard: View {
    let batch: OCVisitorFeedbackBatch
    var showsBatchNote = true
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsBatchNote {
                Text(verbatim: batch.title)
                    .font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(batch.quotes.indices, id: \.self) { index in
                let quote = batch.quotes[index]
                let number = quote.number ?? index + 1
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: quote.displayAuthor).font(.subheadline.weight(.semibold))
                        if quote.emailVerified {
                            Image(systemName: "checkmark.seal")
                                .font(.caption.weight(.semibold)).foregroundStyle(palette.channelTint("teal"))
                                .accessibilityLabel("Email verified")
                        }
                    }
                    if !quote.emailVerified {
                        Text("Name unverified").font(.caption).foregroundStyle(palette.muted)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(number, format: .number).font(.caption.weight(.semibold))
                            .padding(.horizontal, 4).frame(minWidth: 20, minHeight: 20)
                            .foregroundStyle(Color.ocMarkInk(scheme))
                            .background(Color.ocMark(scheme), in: .capsule)
                            .accessibilityLabel("Comment \(number)")
                        Text(verbatim: location(quote)).font(.caption).foregroundStyle(palette.muted)
                    }
                    Text(verbatim: "“\(quote.text)”").font(.body)
                    note(quote.note)
                }
                .padding(.leading, 12)
                .background(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1).fill(Color.ocMark(scheme))
                        .frame(width: 2).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
            if showsBatchNote { note(batch.note) }
        }
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func location(_ quote: OCVisitorFeedbackBatch.Quote) -> String {
        let place = quote.place ?? String(localized: "Shared page")
        let version = quote.versionLabel.map { label in
            quote.earlierVersion ? String(localized: "Earlier version (v\(label))") : String(localized: "Version \(label)")
        } ?? (quote.earlierVersion ? String(localized: "Earlier version") : nil)
        return [place, version].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func note(_ raw: String) -> some View {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            Text("You: \(Text(verbatim: text))").font(.callout)
                .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: .rect(cornerRadius: 7))
        }
    }
}
