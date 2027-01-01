import SwiftUI

/// Where the pictures of a decision are read from.
struct OCDecisionPictures: Sendable {
    let api: OCAPI
    let directory: String

    struct Key: Hashable {
        let server: UUID
        let directory: String
        let preview: String
    }

    func key(for preview: String) -> Key { Key(server: api.scopeID, directory: directory, preview: preview) }

    enum Source: Hashable, Sendable {
        case file(String)
        case artifact(String)

        var artifactReader: URL? {
            guard case .artifact(let id) = self,
                  let path = URL(string: OCArtifactLibrary.publishedPath + "/" + id + "/view/") else { return nil }
            return OCArtifactViewLink.transcriptURL(for: path)
        }
    }

    static func folder(for form: OCValue, fallback: String?) -> String? {
        if let folder = form["location"]["directory"].string, !folder.isEmpty { return folder }
        return fallback.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A file in the project, or an artifact by its link.
    static func source(_ preview: String, directory: String) -> Source? {
        let trim = CharacterSet(charactersIn: "`<> ").union(.whitespacesAndNewlines)
        let raw = preview.trimmingCharacters(in: trim)
        let linked = raw.wholeMatch(of: /\[[^\]]+\]\(([^)]+)\)/)
        let text = linked.map { $0.1.trimmingCharacters(in: trim) } ?? raw
        if text.wholeMatch(of: /art_[A-Za-z0-9_-]+/) != nil { return .artifact(text) }
        if let url = URLComponents(string: text) {
            let scheme = url.scheme?.lowercased()
            let web = (scheme == "https" || scheme == "http") && url.host != nil
            if (web || text.hasPrefix("/")), let id = nativeArtifact(in: url.path) { return .artifact(id) }
            if web {
                return url.path.split(separator: "/")
                    .last(where: { $0.wholeMatch(of: /art_[A-Za-z0-9_-]+/) != nil })
                    .map { Source.artifact(String($0)) }
            }
        }
        let path = if linked != nil, let url = URL(string: text), let link = OCFileLink.url(for: url) {
            OCFileLink.path(of: link) ?? text
        } else { text }
        return OCFileLink.inProject(path, directory: directory).map(Source.file)
    }

    private static func nativeArtifact(in path: String) -> String? {
        let route = OCArtifactLibrary.publishedPath + "/"
        guard path.hasPrefix(route), let id = path.dropFirst(route.count).split(separator: "/", omittingEmptySubsequences: false).first,
              id.wholeMatch(of: /art_[A-Za-z0-9_-]+/) != nil else { return nil }
        return String(id)
    }

    enum Picture: Sendable {
        case image(CGImage)
        case page(name: String, path: String, html: Data, slides: Int?, read: OCArtifactRead)
    }

    struct Preview: Sendable {
        let picture: Picture
        var artifact: OCArtifactItem?
    }

    func load(_ preview: String, name: String) async throws -> Picture? {
        guard let source = Self.source(preview, directory: directory) else { return nil }
        return try await load(source, name: name)?.picture
    }

    func load(_ source: Source, name: String? = nil) async throws -> Preview? {
        switch source {
        case .file(let path):
            let item = OCProjectPicture(id: "choice:\(directory):\(path)", name: name ?? OCPath.name(of: path),
                                        path: path, directory: directory)
            return Preview(picture: .image(try await OCMediaThumbnails.load(api, .project(item)).0))
        case .artifact(let id):
            let library = OCArtifactLibrary(api: api)
            let payload = try await library.publishedContent(id)["data"]
            guard let glance = OCArtifactGlance(payload, library: library), glance.item.source == .published(id) else { return nil }
            switch glance.picture {
            case let .page(path, html, slides, read):
                let name = [api.scopeID.uuidString, glance.item.pinID, glance.version].joined(separator: ".")
                return Preview(picture: .page(name: name, path: path, html: html, slides: slides, read: read),
                               artifact: glance.item)
            case .plain:
                let image = try await Self.publishedImage(payload, item: glance.item, library: library)
                return image.map { Preview(picture: .image($0), artifact: glance.item) }
            case .table:
                return nil
            }
        }
    }

    private static func publishedImage(_ payload: OCValue, item: OCArtifactItem, library: OCArtifactLibrary) async throws -> CGImage? {
        guard item.kind == .image, (item.filename as NSString).pathExtension.lowercased() != "svg",
              let entry = payload["info"]["entry"].string else { return nil }
        let bytes: Data
        if let content = payload["files"][entry].string {
            guard content.utf8.count <= OCArtifactLibrary.rasterThumbnailLimit else { return nil }
            bytes = Data(content.utf8)
        } else if payload["info"]["provider"].string == "local" {
            bytes = try await library.thumbnailBytes(item, path: entry, rasterImage: true)
        } else { return nil }
        return await OCArtifactLibrary.rasterThumbnail(bytes)
    }
}

/// Compare what the previews actually open, not how the question wrote their links.
struct OCDecisionPreviewSet {
    typealias Source = OCDecisionPictures.Source

    struct Entry: Equatable {
        let source: Source
        let label: String?
    }

    let sources: Set<Source>
    private let choices: [(value: String, recommended: Bool, entry: Entry)]

    init(options: [OCFormOption], directory: String) {
        choices = options.compactMap { option in
            guard let preview = option.preview, let source = OCDecisionPictures.source(preview, directory: directory)
            else { return nil }
            return (option.value, option.isRecommended, Entry(source: source, label: option.label))
        }
        sources = Set(choices.map(\.entry.source))
    }

    func browseable(loaded: Set<Source>) -> [Entry] {
        var remaining = loaded
        return choices.compactMap { remaining.remove($0.entry.source) != nil ? $0.entry : nil }
    }

    func shown(selected: [String], picked: String? = nil, browsed: Source? = nil, loaded: Set<Source>) -> Entry? {
        guard !loaded.isEmpty else { return nil }
        if sources.count == 1, let source = sources.first, loaded.contains(source) {
            return Entry(source: source, label: nil)
        }
        if let browsed, loaded.contains(browsed), let entry = choices.first(where: { $0.entry.source == browsed })?.entry {
            return entry
        }
        let latest = picked.map { selected.contains($0) ? [$0] : [] } ?? []
        for value in latest + selected.reversed() {
            if let entry = choices.first(where: { $0.value == value })?.entry { return entry }
        }
        return choices.first { $0.recommended && loaded.contains($0.entry.source) }?.entry
            ?? browseable(loaded: loaded).first
    }
}

/// Load each source once. Labels and answer actions do not wait for the pictures.
struct OCDecisionPreviewContent<Content: View>: View {
    typealias Source = OCDecisionPictures.Source
    typealias Preview = OCDecisionPictures.Preview
    let pictures: OCDecisionPictures
    let options: [OCFormOption]
    @ViewBuilder let content: (OCDecisionPreviewSet, [Source: Preview]?) -> Content
    @Environment(\.ocDecisionSelection) private var selection
    @State private var result: Reading?
    @State private var deferred: Reading?

    private struct Request: Equatable {
        let server: UUID
        let directory: String
        let sources: Set<Source>
    }

    private struct Reading {
        let request: Request
        let pictures: [Source: Preview]
    }

    var body: some View {
        let set = OCDecisionPreviewSet(options: options, directory: pictures.directory)
        let request = Request(server: pictures.api.scopeID, directory: pictures.directory, sources: set.sources)
        content(set, result?.request == request ? result?.pictures : nil)
            .task(id: request) {
                let previous = result?.request == request ? result?.pictures ?? [:] : [:]
                let missing = request.sources.subtracting(previous.keys)
                guard !missing.isEmpty else { return }
                let loader = pictures
                let loaded = await withTaskGroup(of: (Source, Preview?).self) { group in
                    var next = missing.makeIterator()
                    func enqueue(_ source: Source) {
                        group.addTask { (source, try? await loader.load(source)) }
                    }
                    for _ in 0..<4 {
                        guard let source = next.next() else { break }
                        enqueue(source)
                    }
                    var loaded = previous
                    while let (source, picture) = await group.next() {
                        if Task.isCancelled { group.cancelAll(); break }
                        loaded[source] = picture
                        if let source = next.next() { enqueue(source) }
                    }
                    return loaded
                }
                guard !Task.isCancelled else { return }
                let reading = Reading(request: request, pictures: loaded)
                // A newly visible preview must not move a row while its text is held.
                if selection?.isActive == true { deferred = reading }
                else { result = reading }
            }
            .onChange(of: selection?.isActive) { _, selecting in
                guard selecting != true, let deferred else { return }
                self.deferred = nil
                if deferred.request == request { result = deferred }
            }
    }
}

private struct OCLoadedChoicePicture: View {
    let picture: OCDecisionPictures.Picture
    var fits = false
    var cropsPortrait = false

    var body: some View {
        switch picture {
        case .image(let image):
            let bitmap = Image(decorative: image, scale: 1)
            if fits {
                OCDecisionPreviewRaster(image: bitmap, size: CGSize(width: image.width, height: image.height),
                                        cropsPortrait: cropsPortrait)
            } else {
                bitmap.resizable().aspectRatio(contentMode: .fill)
            }
        case let .page(name, path, html, slides, read):
            OCArtifactPicture(name: name, path: path, html: html, slides: slides, read: read, isVisible: true,
                              fits: fits, cropsPortrait: cropsPortrait)
                .id(name)
        }
    }
}

/// A tall mockup is read from the top. Tapping it still opens the complete picture.
struct OCDecisionPreviewRaster: View {
    let image: Image
    let size: CGSize
    let cropsPortrait: Bool

    var body: some View {
        let crops = cropsPortrait && size.height > size.width
        GeometryReader { room in
            image.resizable().aspectRatio(contentMode: crops ? .fill : .fit)
                .frame(width: room.size.width, height: room.size.height, alignment: crops ? .top : .center)
                .clipped()
        }
    }
}

/// What a choice looks like, filling the room it is given.
struct OCChoicePicture: View {
    let preview: String
    let name: String
    let pictures: OCDecisionPictures
    var fits = false
    @Environment(\.duetPalette) private var palette
    @State private var result: (key: OCDecisionPictures.Key, picture: OCDecisionPictures.Picture?)?

    var body: some View {
        let key = pictures.key(for: preview)
        // An overlay, because a picture that fills its room would widen the whole conversation.
        (fits ? Color.clear : palette.subtle)
            .overlay { content(for: key) }
            .clipped()
            .task(id: key) { await load(key) }
    }

    @ViewBuilder private func content(for key: OCDecisionPictures.Key) -> some View {
        if let result, result.key == key {
            if let picture = result.picture {
                OCLoadedChoicePicture(picture: picture, fits: fits).allowsHitTesting(false)
            } else {
                Image(systemName: "photo").font(.title2).foregroundStyle(palette.muted)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func load(_ key: OCDecisionPictures.Key) async {
        if let result, result.key == key, result.picture != nil { return }
        let picture = try? await pictures.load(key.preview, name: name)
        guard !Task.isCancelled else { return }
        result = (key, picture)
    }
}

/// The whole card belongs to the enclosing scroll view; choices never squeeze its picture.
struct OCDecisionChoiceStack: Layout {
    let showsPreview: Bool
    let wide: Bool

    private var previewHeight: CGFloat { showsPreview ? (wide ? 320 : 260) : 0 }
    private var spacing: CGFloat { showsPreview ? 8 : 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = subviews[1].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: rows.width, height: previewHeight + spacing + rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: previewHeight))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + previewHeight + spacing), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Browsing the preview is independent of answering the question.
struct OCDecisionPreviewButton: View {
    let picture: OCDecisionPictures.Picture?
    let label: String?
    let position: Int?
    let count: Int
    var canOpenWithoutPicture = false
    let open: () -> Void
    let step: (Int) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(spacing: 0) {
            Button(action: open) {
                VStack(spacing: 0) {
                    palette.subtle
                        .overlay {
                            if let picture { OCLoadedChoicePicture(picture: picture, fits: true, cropsPortrait: true) }
                            else { Image(systemName: "photo").foregroundStyle(palette.muted) }
                        }
                        .clipped()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    HStack(spacing: 6) {
                        if let label, picture != nil {
                            Text(verbatim: label).lineLimit(1)
                        } else if let label {
                            Text("\(label) — Preview unavailable").lineLimit(1)
                        } else {
                            Text("Open preview")
                        }
                        Spacer(minLength: 4)
                        if let position, count > 1 {
                            Text("\(position) of \(count)").monospacedDigit()
                        }
                        if picture != nil { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 10)
                    .padding(.trailing, count > 1 ? 88 : 0)
                    .frame(minHeight: 44)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(OCReadableButtonStyle())
            .disabled(picture == nil && !canOpenWithoutPicture)
            .accessibilityLabel(label.map { picture == nil && !canOpenWithoutPicture ? String(localized: "\($0) — Preview unavailable") :
                String(localized: "Open preview: \($0)") } ?? String(localized: "Open preview"))
            .accessibilityIdentifier("opencode.form.preview")
        }
        .overlay(alignment: .bottomTrailing) {
            if count > 1 {
                HStack(spacing: 0) {
                    browse("Previous preview", icon: "chevron.left", by: -1)
                    browse("Next preview", icon: "chevron.right", by: 1)
                }
            }
        }
        .background(palette.subtle)
        .clipShape(.rect(cornerRadius: 14))
        #if os(iOS)
        .gesture(OCCardSwipe(canGoNext: enabled && count > 1, canGoBack: enabled && count > 1,
                             ended: { step($0 ? 1 : -1) }))
        .ocYieldsChatSwipe { _ in count > 1 }
        #else
        .gesture(DragGesture(minimumDistance: 24).onEnded { value in
            let distance = value.translation
            if count > 1, abs(distance.width) > 48, abs(distance.width) > 1.8 * abs(distance.height) {
                step(distance.width < 0 ? 1 : -1)
            }
        })
        #endif
    }

    private func browse(_ name: LocalizedStringKey, icon: String, by amount: Int) -> some View {
        Button { step(amount) } label: {
            Image(systemName: icon).font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(OCReadableButtonStyle())
        .accessibilityLabel(Text(name))
    }
}

/// A picture that isn't a published artifact can still be read full size.
struct OCLargeChoice: View {
    let label: String?
    let picture: OCDecisionPictures.Picture
    let close: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44).background(.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Close")
            }
            Color.clear.overlay { OCLoadedChoicePicture(picture: picture, fits: true) }
                .accessibilityElement()
                .accessibilityLabel(label ?? String(localized: "Preview"))
                .accessibilityAddTraits(.isImage)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .ocOnEscape(perform: close)
    }
}
