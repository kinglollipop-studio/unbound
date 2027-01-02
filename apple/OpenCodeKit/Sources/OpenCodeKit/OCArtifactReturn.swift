import Foundation
import SwiftUI

extension EnvironmentValues {
    @Entry var ocArtifactReading: OCArtifactReading?
}

/// The open reader, not a cached copy of the artifact or its private page workspace.
struct OCArtifactReturn: Codable, Equatable, Sendable {
    enum Reference: Codable, Equatable, Sendable {
        case published(String, workspace: String?)
        case file(directory: String, path: String, workspace: String?)

        init(_ item: OCArtifactItem) {
            switch item.source {
            case .published(let id): self = .published(id, workspace: item.workspace)
            case .file(let directory, let path): self = .file(directory: directory, path: path, workspace: item.workspace)
            }
        }

        func resolve(using library: OCArtifactLibrary) async throws -> (OCArtifactItem, OCValue?)? {
            switch self {
            case .published(let id, let workspace):
                let content = try await library.publishedContent(id)
                guard let item = OCArtifactItem(published: content["data"]["info"], workspace: workspace),
                      item.source == .published(id) else { return nil }
                return (item, content)
            case .file(let directory, let path, let workspace):
                guard let parts = OCArtifactPath.components(path), parts.count >= 2, parts.first == "Artifacts",
                      let entry = try await library.fileForReturn(directory: directory, path: path,
                                                                  folder: parts.dropLast().joined(separator: "/"))
                else { return nil }
                return (OCArtifactItem(location: .init(directory: directory, title: workspace ?? ""), file: entry), nil)
            }
        }
    }

    struct Visit: Codable, Equatable, Sendable {
        let id: String
        let channelID: String
        let fromBoard: Bool
        var direct = false
    }

    struct Reading: Codable, Equatable, Sendable {
        struct PDFPlace: Codable, Equatable, Sendable {
            let page: Int
            let x: Double
            let y: Double
        }

        var path: String?
        var source = false
        var scroll: Double?
        var webPath: String?
        var nativeScroll: Double?
        var markdown: OCMarkdownPlace?
        var sourceScroll: Double?
        var slide = 0
        var pdf: PDFPlace?
    }

    let item: Reference
    let originID: String
    let tab: String
    let task: Visit?
    let taskPage: String?
    var lastRootID: String?
    var expanded = false
    var reading = Reading()
    var presentingChat: String?
    var reviewFromQuestion: OCMockupReview.Target?
    var delivery: OCArtifactItem.Delivery?
}

/// The reader’s place, also checkpointed for reopening the app.
@MainActor final class OCArtifactReading {
    var path: String?
    var source: Bool
    var place = OCPagePlace()
    var firstPublication: OCValue?
    var questionTarget: OCMockupReview.Target?
    var leftQuestionVersion = false
    var changed: (() -> Void)?
    private var swipeBlockers = Set<UUID>()

    var canSwipeBack: Bool { swipeBlockers.isEmpty }

    func setSwipeBlocked(_ blocked: Bool, by owner: UUID) {
        if blocked { swipeBlockers.insert(owner) }
        else { swipeBlockers.remove(owner) }
    }

    init(_ reading: OCArtifactReturn.Reading = .init(), publication: OCValue? = nil) {
        path = reading.path
        source = reading.source
        place.scroll = reading.scroll
        place.webPath = reading.webPath
        place.nativeScroll = reading.nativeScroll
        place.markdown = reading.markdown
        place.sourceScroll = reading.sourceScroll
        place.slide = max(0, reading.slide)
        place.pdf = reading.pdf
        firstPublication = publication
    }

    var saved: OCArtifactReturn.Reading {
        .init(path: path, source: source, scroll: place.readWebScroll?() ?? place.scroll, webPath: place.webPath, nativeScroll: place.nativeScroll,
              markdown: place.markdown ?? place.readMarkdown?(),
              sourceScroll: place.sourceScroll, slide: place.slide, pdf: place.readPDF?() ?? place.pdf)
    }

    func select(_ path: String) {
        guard self.path != path else { return }
        self.path = path
        source = false
        place = OCPagePlace()
        changed?()
    }
}

/// An inner surface can keep the reader open without disabling its explicit Close button.
struct OCArtifactSwipeGuard: ViewModifier {
    let blocked: Bool
    @Environment(\.ocArtifactReading) private var reading
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: blocked, initial: true) { _, blocked in reading?.setSwipeBlocked(blocked, by: owner) }
            .onDisappear { reading?.setSwipeBlocked(false, by: owner) }
    }
}
