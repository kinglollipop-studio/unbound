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

/// One back action per visible layer, local to an actual reader opening.
@MainActor
final class OCArtifactBack {
    enum Layer: Int {
        case ownerEditor, visitor, visitorDetail, visitorInspector, dictation
    }

    private struct Entry {
        let layer: Layer
        let owner: UUID
        let dismiss: @MainActor () -> Void
    }

    private var entries: [Entry] = []

    var top: UUID? { entries.sorted { $0.layer.rawValue < $1.layer.rawValue }.last?.owner }

    func set(_ layer: Layer, owner: UUID, dismiss: @escaping @MainActor () -> Void) {
        remove(owner)
        entries.append(.init(layer: layer, owner: owner, dismiss: dismiss))
    }

    func remove(_ owner: UUID) {
        entries.removeAll { $0.owner == owner }
    }

    /// Nothing underneath takes over a gesture that started on a layer which has already closed.
    @discardableResult func perform(ifTop owner: UUID) -> Bool {
        guard top == owner, let entry = entries.first(where: { $0.owner == owner }) else { return false }
        entry.dismiss()
        return true
    }
}

extension EnvironmentValues {
    @Entry var ocArtifactBack: OCArtifactBack?
}

struct OCArtifactBackLayer: ViewModifier {
    let layer: OCArtifactBack.Layer
    var active = true
    let dismiss: @MainActor () -> Void
    @Environment(\.ocArtifactBack) private var back
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, active in
                if active { back?.set(layer, owner: owner, dismiss: dismiss) }
                else { back?.remove(owner) }
            }
            .onDisappear { back?.remove(owner) }
    }
}
