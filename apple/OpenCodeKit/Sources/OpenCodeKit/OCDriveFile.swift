import CoreGraphics
import SwiftUI

/// A file that a turn saved to Google Drive or copied from it, taken from the tool's own record.
struct OCDriveFile: Hashable, Identifiable, Sendable {
    enum Action: Hashable {
        case saved, opened
        /// Kept on the server until Drive can take it. The value finds it again.
        case waiting(String)
    }

    let action: Action
    let id: String
    let name: String
    let size: Int64?
    let folder: String?
    let url: URL?
    let isHeld: Bool

    init?(_ value: OCValue) {
        guard let name = OCIntegrationAuth.display(value["name"].string, limit: 1000) else { return nil }
        switch value["action"].string {
        case "saved": action = .saved
        case "opened": action = .opened
        case "waiting":
            guard let item = value["waiting"].string, !item.isEmpty else { return nil }
            action = .waiting(item)
        default: return nil
        }
        if case .waiting(let item) = action {
            id = item
            isHeld = value["held"].bool == true
        } else {
            guard let file = value["id"].string, !file.isEmpty else { return nil }
            id = file
            isHeld = false
        }
        self.name = name
        size = value["size"].int.map { Int64($0) }
        folder = OCIntegrationAuth.display(value["folder"].string, limit: 1000)
        // The address comes from a tool's record, so only Google's own is opened.
        url = OCIntegrationAuth.httpsURL(value["url"].string).flatMap { ["drive.google.com", "docs.google.com"].contains($0.host()) ? $0 : nil }
    }

    /// Each file once per turn, below the last thing it says.
    static func placed(in rows: [OCMessage], shown: Set<String>, working: Bool) -> [String: [Self]] {
        // A later warning for a held upload shouldn't move existing file cards.
        let anchors = shown.subtracting(rows.lazy.filter { OCInternalMessages.driveUploadNotice($0) != nil }.map(\.id))
        return OCTurnItems.placed(in: rows, shown: anchors, working: working) { part, files in
            guard part["type"].string == "tool", ["drive_save", "drive_open"].contains(part["name"].string),
                  part["state"]["status"].string == "completed", let file = Self(part["state"]["metadata"]["unboundDrive"]) else { return }
            // A file that waited first and was then saved again shows as it is now.
            files.removeAll { $0.id == file.id || ($0.name == file.name && $0.isWaiting) }
            files.append(file)
        }
    }

    var isWaiting: Bool { if case .waiting = action { true } else { false } }

    var detail: String {
        if isWaiting { return String(localized: "Waiting to go to Google Drive") }
        return [size?.formatted(.byteCount(style: .file)), folder].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A Google Drive file in the conversation, or an upload that hasn't been confirmed.
struct OCDriveFileCard: View {
    let file: OCDriveFile
    let drive: OCGoogleDrive
    let isVisible: Bool
    var onOpen: (OCDriveOpen) -> Void = { _ in }
    @State private var outcome: OCGoogleDrive.UploadOutcome?
    @State private var onScreen = false
    @State private var confirming: OCGoogleDrive.UploadDecision?
    @State private var resolving: OCGoogleDrive.UploadDecision?
    @State private var problem: String?
    @State private var pollRound = 0
    @State private var opening = false
    @State private var supportsPreview: Bool?
    @State private var preview: PreviewState = .none
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL

    private enum PreviewState {
        case none, loading, ready(CGImage), tooLarge, unavailable
    }

    private var upload: OCGoogleDrive.UploadOutcome? {
        guard file.isWaiting else { return nil }
        return outcome ?? (file.isHeld ? .held(nil) : .waiting)
    }

    private var now: OCDriveFile {
        if case .saved(let sent) = upload { return sent }
        return file
    }

    private var mediaKind: OCDriveMediaKind? {
        guard !now.isWaiting else { return nil }
        return OCDriveMediaKind(filename: now.name)
    }

    private var driveURL: URL? {
        if let url = now.url { return url }
        guard !now.isWaiting else { return nil }
        return URL(string: "https://drive.google.com/file/d/" + OCAPI.segment(now.id) + "/view")
    }

    private var heldReason: String? {
        guard case .held(let reason) = upload else { return nil }
        return reason ?? OCGoogleDrive.heldWarning
    }

    private var detail: String {
        switch upload {
        case .held: String(localized: "Upload on hold")
        case .discarded: String(localized: "Waiting copy discarded")
        case .gone: String(localized: "Upload status unavailable")
        default: now.detail
        }
    }

    private var pollID: Int? {
        guard isVisible, onScreen, resolving == nil else { return nil }
        switch upload {
        case .waiting, .held: return pollRound
        default: return nil
        }
    }

    private var previewKey: String? {
        Self.previewKey(isVisible: isVisible, onScreen: onScreen, isWaiting: now.isWaiting,
                        id: now.id, name: now.name, mediaKind: mediaKind, supportsPreview: supportsPreview)
    }

    static func previewKey(isVisible: Bool, onScreen: Bool, isWaiting: Bool, id: String, name: String,
                           mediaKind: OCDriveMediaKind?, supportsPreview: Bool?) -> String? {
        guard isVisible, onScreen, !isWaiting, mediaKind != nil, supportsPreview != false else { return nil }
        return id + " " + name
    }

    static func showsPreview(mediaKind: OCDriveMediaKind?, supportsPreview: Bool?) -> Bool {
        mediaKind != nil && supportsPreview == true
    }

    var body: some View {
        Group {
            if !now.isWaiting {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Button(action: openFile) {
                            heading
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(now.name)
                        .accessibilityValue(detail)
                        .accessibilityHint("Opens the file")
                        .accessibilityIdentifier("message.drive." + file.id)
                        if let url = driveURL {
                            Button { openURL(url) } label: {
                                Label("Open in Drive", systemImage: "arrow.up.right.square")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(palette.accentInk)
                                    .lineLimit(1)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("message.drive.open." + file.id)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    if Self.showsPreview(mediaKind: mediaKind, supportsPreview: supportsPreview) {
                        Button(action: openFile) {
                            previewBox
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    }
                }
            } else {
                statusCard
            }
        }
        .multilineTextAlignment(.leading)
        .duetCard(cornerRadius: 18)
        .frame(maxWidth: 340)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onScrollVisibilityChange(threshold: 0.05) { onScreen = $0 }
        .task(id: previewKey) { await loadPreview() }
        .task(id: pollID) {
            guard let round = pollID else { return }
            // Looks when it comes into view, then once a minute while it stays there.
            while !Task.isCancelled, pollID == round {
                let found = try? await drive.outcome(file.id)
                // The explicit choice supersedes a poll that started before it.
                guard !Task.isCancelled, pollID == round else { return }
                if let found, found != upload {
                    outcome = found
                    if heldReason == nil { problem = nil }
                }
                guard pollID == round else { return }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    @ViewBuilder private var previewBox: some View {
        ZStack {
            palette.subtle
            switch preview {
            case .ready(let image):
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if mediaKind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 38))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.45))
                }
            case .loading, .none:
                ProgressView()
            case .tooLarge:
                VStack(spacing: 5) {
                    Image(systemName: mediaKind == .video ? "film" : "photo")
                        .font(.title2)
                    Text("Too large to preview").font(.caption)
                }
                .foregroundStyle(palette.muted)
            case .unavailable:
                Image(systemName: mediaKind == .video ? "film" : "photo")
                    .font(.title2)
                    .foregroundStyle(palette.muted)
            }
        }
        .frame(height: 160)
        .frame(maxWidth: .infinity)
        .clipped()
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }

    private func loadPreview() async {
        guard previewKey != nil, let kind = mediaKind, !now.isWaiting else { return }
        if case .ready = preview { return }
        if case .tooLarge = preview { return }
        if case .unavailable = preview { return }
        preview = .loading
        do {
            let info = try await drive.fileInfo(now.id)
            try Task.checkCancellation()
            supportsPreview = true
            if let size = info.size, size > OCDrivePreviewLimits.automaticBytes {
                preview = .tooLarge
                return
            }
            guard kind == .video ? info.isVideoPreview : info.isImagePreview else {
                preview = .unavailable
                return
            }
            let image = try await OCDriveThumbnails.load(info, from: drive)
            try Task.checkCancellation()
            preview = .ready(image)
        } catch is CancellationError {
        } catch let error as OCError where error.driveInlineUnavailable {
            supportsPreview = false
            preview = .none
        } catch {
            if !Task.isCancelled { preview = .unavailable }
        }
    }

    private func openFile() {
        guard !opening, !now.isWaiting else { return }
        opening = true
        Task {
            defer { opening = false }
            do {
                let info = try await drive.fileInfo(now.id)
                onOpen(OCDriveOpen(url: driveURL, name: now.name, fileID: now.id, info: info, failure: nil))
            } catch let error as OCError where error.driveInlineUnavailable {
                if let url = driveURL { openURL(url) }
            } catch {
                onOpen(OCDriveOpen(url: driveURL, name: now.name, fileID: now.id, info: nil,
                                   failure: OCServerSelection.explain(error)))
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("message.drive." + file.id)
            if let heldReason {
                Text(verbatim: heldReason).font(.subheadline).foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                heldActions
                if let resolving {
                    ProgressView(resolving == .retry ? "Requesting retry…" : "Discarding waiting copy…")
                        .font(.subheadline)
                }
                if let problem {
                    Text("Couldn’t confirm your choice. \(problem)").font(.subheadline).foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var heading: some View {
        HStack(spacing: 12) {
            ConnectionLogo(service: "google-drive", title: "Google Drive", size: 34, framed: false)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: now.name).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
                if !detail.isEmpty {
                    Text(verbatim: detail).font(.subheadline).foregroundStyle(heldReason == nil ? palette.muted : palette.ink)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var heldActions: some View {
        VStack(spacing: 4) {
            Button("Retry upload") { confirming = .retry }.buttonStyle(OCWideButtonStyle(.secondary))
            Button("Discard waiting copy") { confirming = .discard }.buttonStyle(OCWideButtonStyle(.ghost))
        }
        .disabled(resolving != nil)
        .confirmationDialog(confirming == .discard ? "Discard this waiting copy?" : "Retry this upload?",
                            isPresented: Binding { confirming != nil } set: { if !$0 { confirming = nil } },
                            titleVisibility: .visible, presenting: confirming) { choice in
            switch choice {
            case .retry: Button("Retry upload") { resolve(choice) }
            case .discard: Button("Discard waiting copy", role: .destructive) { resolve(choice) }
            }
        } message: { choice in
            switch choice {
            case .retry:
                Text("This sends the upload again. If it already reached Google Drive, retrying may create a second copy.")
            case .discard:
                Text("The waiting copy may be the only complete copy. Discarding it leaves any original file and anything already in Google Drive unchanged.")
            }
        }
    }

    private func resolve(_ choice: OCGoogleDrive.UploadDecision) {
        guard heldReason != nil, resolving == nil else { return }
        resolving = choice
        problem = nil
        pollRound += 1
        Task {
            defer { resolving = nil }
            do { outcome = try await drive.resolveUpload(file.id, decision: choice) }
            catch { problem = OCServerSelection.explain(error) }
        }
    }
}

/// Places what a turn made under the last message it shows, once per turn.
enum OCTurnItems {
    static func placed<Item: Identifiable>(in rows: [OCMessage], shown: Set<String>, working: Bool,
                                           collect: (OCValue, inout [Item]) -> Void) -> [String: [Item]] {
        var result: [String: [Item]] = [:]
        var made: [Item] = []
        var place: String?
        func finish() {
            if let place, !made.isEmpty {
                let earlier = result[place, default: []].filter { old in !made.contains { $0.id == old.id } }
                result[place] = earlier + made
            }
            made = []
        }
        for row in rows {
            if row.type == "user" { finish() }
            if row.type == "assistant" { for part in row.raw["content"].array { collect(part, &made) } }
            if shown.contains(row.id) { place = row.id }
        }
        if !working { finish() }
        return result
    }
}
