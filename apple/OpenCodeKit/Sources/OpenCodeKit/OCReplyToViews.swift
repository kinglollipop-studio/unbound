import SwiftUI

/// The quoted message, in the message box and on top of the answer.
struct OCReplyQuote: View {
    let reply: OCReplyTo
    let ink: Color
    let bar: Color
    var lines = 2
    /// Said in the message box, where a bare quote reads like a message that wasn't sent.
    var announces = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5).fill(bar).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: announces ? reply.announcement : reply.name).font(.footnote.weight(.semibold))
                Text(verbatim: reply.quote.replacingOccurrences(of: "\n", with: " "))
                    .font(.footnote).lineLimit(lines).opacity(0.78)
            }
            .multilineTextAlignment(.leading)
        }
        .foregroundStyle(ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Reply to \(reply.name): \(reply.quote)"))
    }
}
