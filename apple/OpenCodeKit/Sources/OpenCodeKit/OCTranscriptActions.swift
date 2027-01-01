import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
@discardableResult
func copyOCTranscriptText(_ text: String) -> Bool {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(text, forType: .string)
    #else
    let board = UIPasteboard.general
    board.string = text
    return board.string == text
    #endif
}

struct OCCopyIconButton: View {
    let text: String
    var transcriptKey: String? = nil
    var height: CGFloat = 40
    @Environment(\.ocOpenedParts) private var parts
    @State private var local = OCCopyFeedback()

    var body: some View {
        let feedback = transcriptKey != nil ? parts?.copyFeedback ?? local : local
        let key = transcriptKey ?? ""
        let copied = feedback.isCopied(key)
        Button {
            if feedback.copy(text, key: key, write: copyOCTranscriptText) != nil {
                AccessibilityNotification.Announcement(String(localized: "Copied")).post()
            }
        } label: {
            // Reserve both glyphs' space at every text size, without a motion transition.
            ZStack {
                Image(systemName: "doc.on.doc").opacity(copied ? 0 : 1)
                Image(systemName: "checkmark").opacity(copied ? 1 : 0)
            }
            .transaction { $0.animation = nil }
            .frame(minWidth: 44, minHeight: height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy code")
        .accessibilityValue(copied ? "Copied" : "")
    }
}

#if os(iOS)
struct OCTranscriptShare: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
