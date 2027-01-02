import SwiftUI

extension OCOutgoing {
    /// The transcript uses the same words, quote and pastes before and after receipt.
    var localMessage: OCMessage? {
        var metadata: OCValue = [OCSessionClient.ownerKey: true]
        if let replyTo { metadata[OCReplyTo.key] = replyTo.metadata }
        if let pastes, !pastes.isEmpty { metadata[OCSentText.pastesKey] = OCSentText.metadata(pastes) }
        if let correction { metadata[OCCorrection.key] = correction.metadata }
        if let visitorFeedback { metadata[OCVisitorFeedbackBatch.key] = visitorFeedback.metadata }
        let attachments: [OCValue] = (kept ?? []).map(\.raw) + files.map {
            ["name": .string($0.name), "mime": .string($0.mime), "data": .string($0.data.base64EncodedString())]
        }
        return try? OCMessage(raw: ["id": .string(id), "type": "user", "text": .string(sentText),
                                    "metadata": metadata, "files": .array(attachments)])
    }

    var copyableText: String? {
        if let visitorFeedback { return visitorFeedback.readableText }
        let words = ([text] + (pastes ?? []).map(\.text)).filter { !$0.isEmpty }.joined(separator: "\n\n")
        return words.contains { !$0.isWhitespace } ? words : nil
    }
}

/// Messages that follow one still on its way.
struct OCWaitingMessages: View {
    let messages: [OCOutgoing]
    let send: (() -> Void)?
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(messages, id: \.id) { message in
                Text(verbatim: message.copyableText ?? message.files.map(\.name).joined(separator: ", "))
                    .lineLimit(2).font(.callout).foregroundStyle(palette.ink)
            }
            Text("Waiting to send").font(.footnote).foregroundStyle(palette.muted)
            if let send {
                OCCardButton("Send now", action: send).accessibilityIdentifier("conversation.waiting.send")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.waiting")
    }
}

/// A message on its way, or one that didn't get through. It always offers a way on, never only a way to lose it.
struct OCUnsentMessage: View {
    let pending: OCOutgoing
    let sending: Bool
    let slow: Bool
    /// Automatic retries have gone on long enough to show the problem and what can be done now.
    var retrying = false
    var manualSend = false
    let problem: String?
    /// What can be done with it now. While its delivery is being confirmed, it can only be copied.
    let retry: (() -> Void)?
    let stop: (() -> Void)?
    let edit: (() -> Void)?
    var showsWords = true
    var announcesFailure = false
    @Environment(\.duetPalette) private var palette
    @State private var copied = false
    @State private var announcedFailure = false

    private var text: String { pending.visitorFeedback?.title ?? (pending.text.isEmpty ? pending.pastes?.first?.opening ?? "" : pending.text) }
    private var failureHeading: String {
        manualSend && !pending.postMayHaveStarted ? String(localized: "Not sent") : pending.deliveryFailureHeading
    }
    private var spokenFailure: String? {
        guard announcesFailure, !sending, let problem else { return nil }
        return String(localized: "\(failureHeading). \(problem)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if sending {
                if showsWords { words }
                Text(slow ? "Still sending…" : pending.correction == nil ? "Sending…" : "Sending edit…")
                    .font(.footnote).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                if slow, let stop { stopButton(stop) }
            } else {
                Label {
                    Text(verbatim: failureHeading)
                        .font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                } icon: { Image(systemName: retrying ? "arrow.triangle.2.circlepath" : "exclamationmark.circle.fill") }
                    .foregroundStyle(palette.warn)
                if showsWords { words }
                Text(verbatim: problem ?? String(localized: "Confirming delivery…"))
                    .font(.footnote).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions(inRow: true) }
                    VStack(spacing: 8) { actions(inRow: false) }
                }
                .padding(.top, 2)
            }
        }
        .padding(sending ? 0 : 12)
        .frame(maxWidth: .infinity, alignment: !showsWords && sending ? .trailing : .leading)
        .background { if !sending { RoundedRectangle(cornerRadius: 17, style: .continuous).fill(palette.subtle) } }
        .padding(.horizontal, sending ? 8 : 0).padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.unsent")
        .onChange(of: sending) { _, sending in
            if sending { announcedFailure = false }
        }
        .onChange(of: spokenFailure, initial: true) { _, failure in
            guard let failure, !announcedFailure else { return }
            announcedFailure = true
            AccessibilityNotification.Announcement(failure).post()
        }
    }

    private var words: some View {
        Text(verbatim: text).lineLimit(sending ? 2 : 4).font(.callout).foregroundStyle(palette.ink)
    }

    private func stopButton(_ stop: @escaping () -> Void) -> some View {
        OCCardButton("Stop trying", action: stop).accessibilityIdentifier("conversation.unsent.stop")
    }

    /// Beside each other, the main button keeps its full words and the others share what is left.
    @ViewBuilder private func actions(inRow: Bool) -> some View {
        // Whether a command ran can't be known, so it isn't sent twice.
        if let retry {
            OCCardButton(manualSend ? "Send" : "Send again", .main, action: retry).fixedSize(horizontal: inRow, vertical: false)
                .accessibilityIdentifier("conversation.unsent.retry")
        }
        if let stop {
            stopButton(stop)
        }
        if let edit {
            OCCardButton("Edit", action: edit).accessibilityIdentifier("conversation.unsent.edit")
        }
        if let text = pending.copyableText {
            OCCardButton(copied ? "Copied" : "Copy") {
                copyOCTranscriptText(text)
                copied = true
            }
            .accessibilityIdentifier("conversation.unsent.copy")
        }
    }
}
