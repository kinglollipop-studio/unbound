import SwiftUI

/// A Drive file, or the reason it can't be shown, on a page over the chat that opened it.
struct OCDrivePanel: View {
    let drive: OCGoogleDrive
    let open: OCDriveOpen
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Group {
                if let info = open.info {
                    OCFilePreview(drive: drive, info: info, url: open.driveURL)
                        .ocOnEscape { dismiss() }
                } else {
                    ContentUnavailableView {
                        Label(open.fileID == nil ? "Google Drive link" : "Couldn’t show this file here",
                              systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: open.failure ?? String(localized: "This Google Drive file can’t be shown here."))
                    } actions: {
                        if let url = open.driveURL {
                            Button("Open in Drive", systemImage: "arrow.up.right.square") { openURL(url) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("drive.open")
                        }
                    }
                    .ocOnEscape { dismiss() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}
