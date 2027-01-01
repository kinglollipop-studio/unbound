import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Where a reply is shown: its project's pictures are read from here, and what someone opens shows beside it.
struct OCReplyPlace: Equatable {
    let api: OCAPI
    let directory: String
    /// The files that OpenCode made in this conversation.
    var made: Set<String> = []
    /// The files right above a reply that it shows once more, by path in the project.
    var alreadyShown: [String: Set<String>] = [:]
    let open: @MainActor (OCOpened) -> Void
    let play: @MainActor (OCMediaItem) -> Void

    static func == (one: Self, other: Self) -> Bool {
        one.api.scopeID == other.api.scopeID && one.directory == other.directory && one.made == other.made
            && one.alreadyShown == other.alreadyShown
    }
}

extension EnvironmentValues {
    @Entry var ocReplyPlace: OCReplyPlace?
}

/// What can be open on the right, or in the whole window when there is no room.
enum OCOpened: Identifiable, Equatable {
    case artifact(OCArtifactItem)
    case pictures([OCMediaItem], start: Int)
    case drawing(OCDrawing)

    var id: String {
        switch self {
        case .artifact(let item): "artifact.\(item.id)"
        case .pictures(let items, let start): "pictures.\(start)." + items.map(\.id).joined(separator: " ")
        case .drawing(let drawing): "drawing.\(drawing.hashValue)"
        }
    }
}

/// The app's own colors, for drawings and small pieces that use them as `var(--ink)` and so on.
struct OCPageStyle: Equatable {
    let colors: [String: String]
    let runs: Bool
    /// Space around the page. In the conversation its panel has that already.
    let margin: Int

    init(_ palette: DuetPalette, runs: Bool, margin: Int = 0) {
        colors = ["--ink": palette.ink.ocHex, "--muted": palette.muted.ocHex, "--faint": palette.faint.ocHex,
                  "--accent": palette.accent.ocHex, "--accent-soft": palette.accentSoft.ocHex,
                  "--surface": palette.surface.ocHex, "--subtle": palette.subtle.ocHex, "--border": palette.border.ocHex]
        self.runs = runs
        self.margin = margin
    }

    var css: String {
        #if os(iOS)
        let font = "-apple-system-body"
        #else
        let font = "15px/1.5 -apple-system,system-ui,sans-serif"
        #endif
        let names = colors.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";")
        return ":root{\(names)}:where(html){background:var(--surface)}"
            + ":where(body){font:\(font);color:var(--ink);max-width:none;margin:0;padding:\(margin)px}"
            // A drawing is as wide as its panel. Icons inside a working piece keep their size.
            + (runs ? Self.controls : "svg{display:block;width:100%;height:auto}")
            // In the conversation the page is as tall as what is in it, not the other way round.
            + (runs && margin == 0 ? "html,body{min-height:0!important;height:auto!important}" : "")
    }

    /// Plain controls look and measure like the app's own until the piece styles them.
    private static let controls = ":root{accent-color:var(--accent)}:where(body){display:flow-root}"
        + ":where(body>:first-child){margin-top:0}"
        + ":where(input,select,textarea,button){font:inherit;color:inherit}"
        + ":where(input[type=range]){width:100%;height:44px;margin:0}"
        + ":where(button){min-height:44px;padding:0 16px;border:0;border-radius:22px;background:var(--subtle)}"
        + ":where(button[aria-pressed=true]){background:var(--accent-soft);font-weight:600}"

    /// Changes the colors of a page that is already open, so it keeps what someone set in it.
    var script: String {
        colors.sorted { $0.key < $1.key }
            .map { "document.documentElement.style.setProperty('\($0.key)','\($0.value)');" }.joined() + "null"
    }
}

/// A drawing or a small working piece in a reply.
struct OCDrawingPanel: View {
    let drawing: OCDrawing
    let key: String
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocReplyPlace) private var place

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = drawing.title {
                Text(verbatim: title).font(.headline).foregroundStyle(palette.ink).accessibilityAddTraits(.isHeader)
            }
            if drawing.runs {
                OCRunningPiece(drawing: drawing, key: key)
            } else {
                Button { place?.open(.drawing(drawing)) } label: {
                    OCDrawingPicture(drawing: drawing).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .allowsHitTesting(place != nil)
                .frame(maxWidth: 470)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(drawing.detail ?? drawing.title ?? "Drawing")
                .accessibilityHint("Opens the drawing")
                .accessibilityIdentifier("message.drawing." + key)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(palette.border, lineWidth: 1))
        .contextMenu {
            if let place {
                Button("Open larger", systemImage: "arrow.up.left.and.arrow.down.right") { place.open(.drawing(drawing)) }
            }
            Button("Copy code", systemImage: "doc.on.doc") { copyOCTranscriptText(drawing.source) }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Nothing outside the drawing belongs to it.
private let ocNoFiles: OCArtifactRead = { _ in throw URLError(.fileDoesNotExist) }

private struct OCDrawingPicture: View {
    let drawing: OCDrawing
    @Environment(\.duetPalette) private var palette
    @State private var onScreen = false

    var body: some View {
        let style = OCPageStyle(palette, runs: false)
        Color.clear
            .aspectRatio(drawing.shape, contentMode: .fit)
            .overlay {
                OCArtifactPicture(name: "drawing.\(drawing.hashValue).\(style.css.hashValue)", path: "drawing.html",
                                  html: Data(drawing.markup.utf8), slides: nil, read: ocNoFiles,
                                  isVisible: onScreen, style: style)
                    .allowsHitTesting(false)
            }
            .clipped()
            .onScrollVisibilityChange(threshold: 0.01) { onScreen = $0 }
    }
}

/// Only a few pieces run at once. One that was put away starts again when it is back on the screen.
@MainActor @Observable
final class OCRunningPieces {
    static let shared = OCRunningPieces()
    static let most = 4

    private(set) var keys: [String] = []

    func run(_ key: String) {
        guard keys.last != key else { return }
        keys = Array((keys.filter { $0 != key } + [key]).suffix(Self.most))
    }

    func stop(_ key: String) { keys.removeAll { $0 == key } }
}

private struct OCRunningPiece: View {
    let drawing: OCDrawing
    let key: String
    @Environment(\.duetPalette) private var palette
    @State private var height: CGFloat?
    @State private var ready = false
    @State private var failed = false

    /// A longer piece scrolls inside its own panel.
    private static let tallest: CGFloat = 900

    var body: some View {
        let pieces = OCRunningPieces.shared
        let running = pieces.keys.contains(key)
        let tall = height ?? OCPictureShapes.known("piece." + key) ?? 220
        ZStack {
            if running && !failed {
                OCArtifactPage(path: "piece.html", html: Data(drawing.markup.utf8), read: ocNoFiles,
                               onReady: { _ in ready = true }, onFailure: {
                                   (ready, failed) = (false, true)
                                   pieces.stop(key)
                               }, style: OCPageStyle(palette, runs: true),
                               scrolls: tall > Self.tallest) { measured in
                    height = measured
                    OCPictureShapes.keep(measured, for: "piece." + key)
                }
                .opacity(ready ? 1 : 0)
                .accessibilityLabel(drawing.title ?? "Interactive piece")
            } else {
                Button("Start again", systemImage: "play.fill") {
                    failed = false
                    pieces.run(key)
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: min(max(tall, 40), Self.tallest))
        .onScrollVisibilityChange(threshold: 0.01) { if $0 && !failed { pieces.run(key) } }
        .onChange(of: running) { _, running in if !running { ready = false } }
        .accessibilityIdentifier("message.piece." + key)
    }
}

/// The project's pictures that a reply shows with Markdown.
struct OCReplyPictures: View {
    let pictures: [OCReplyPicture]
    let key: String
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocReplyPlace) private var place

    nonisolated static func split(_ pictures: [OCReplyPicture], key: String, directory: String,
                                  alreadyShown: Set<String> = []) -> (shown: [(item: OCMediaItem, isVideo: Bool)],
                                                                      missing: [(offset: Int, picture: OCReplyPicture)]) {
        let visible = pictures.filter { picture in
            picture.path(in: directory).map { !alreadyShown.contains($0) } ?? true
        }
        var shown: [(item: OCMediaItem, isVideo: Bool)] = []
        var missing: [(offset: Int, picture: OCReplyPicture)] = []
        for (index, picture) in visible.enumerated() {
            if let path = picture.path(in: directory) {
                shown.append((.project(OCProjectPicture(id: "\(key).\(index)", name: picture.name, path: path, directory: directory)), picture.isVideo))
            } else {
                missing.append((index, picture))
            }
        }
        return (shown, missing)
    }

    var body: some View {
        // A part's ID starts with its message's.
        let above = place?.alreadyShown.first { key.hasPrefix($0.key + "-") }?.value ?? []
        if let place {
            let split = Self.split(pictures, key: key, directory: place.directory, alreadyShown: above)
            let still = split.shown.filter { !$0.isVideo }.map(\.item)
            if !split.shown.isEmpty || !split.missing.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !still.isEmpty {
                        OCPictureGroup(api: place.api, items: still) { index, items in
                            place.open(.pictures(items, start: index))
                        }
                    }
                    ForEach(split.shown.filter(\.isVideo).map(\.item)) { item in OCVideoPoster(api: place.api, item: item) { place.play(item) } }
                    ForEach(split.missing, id: \.offset) { _, picture in label(picture) }
                }
            }
        } else {
            ForEach(Array(pictures.enumerated()), id: \.offset) { _, picture in label(picture) }
        }
    }

    private func label(_ picture: OCReplyPicture) -> some View {
        Label { Text(verbatim: picture.name.isEmpty ? picture.path : picture.name) } icon: { Image(systemName: picture.isVideo ? "film" : "photo") }
            .foregroundStyle(palette.muted)
    }
}

/// A run of pictures takes one inline frame. Only the visible tiles load thumbnails.
struct OCPictureGroup: View {
    let api: OCAPI
    let items: [OCMediaItem]
    /// Replies already show a lone image as wide as the reply allows.
    var wideSingle = true
    let open: (Int, [OCMediaItem]) -> Void
    @Environment(\.duetPalette) private var palette
    @State private var loaded: [String: (item: OCMediaItem, shape: CGFloat)] = [:]
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    private var side: CGFloat { width == .compact ? 280 : 307 }
    #else
    private let side: CGFloat = 307
    #endif

    var body: some View {
        if items.count > 1 {
            OCPictureTiles(side: side) {
                ForEach(Array(items.prefix(4).enumerated()), id: \.element.id) { index, item in
                    thumbnail(item, at: index, fills: true, position: Text("Picture \(index + 1) of \(items.count)"))
                        .overlay(alignment: .bottomTrailing) {
                            if index == 3, items.count > 4 { more.padding(6) }
                        }
                }
            }
            .clipShape(.rect(cornerRadius: 20))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inline-picture-gallery")
        } else if let item = items.first {
            if wideSingle {
                OCPictureRows {
                    thumbnail(item, at: 0, fills: true)
                        .layoutValue(key: OCPictureShapeKey.self,
                                     value: loaded[item.id]?.shape ?? OCPictureShapes.known(item.id) ?? 4 / 3)
                }
                .frame(maxWidth: 470, alignment: .leading)
            } else {
                thumbnail(item, at: 0, fills: false)
            }
        }
    }

    private func thumbnail(_ item: OCMediaItem, at index: Int, fills: Bool, position: Text? = nil) -> some View {
        OCMediaButton(api: api, item: item, fills: fills, position: position, onPicture: { loaded[item.id] = ($0, $1) }) {
            show(index)
        }
    }

    private var more: some View {
        Button { show(4) } label: {
            Text("+\(items.count - 4)")
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .background(palette.surface, in: Capsule())
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(items.count == 5 ? Text("1 more picture") : Text("\(items.count - 4) more pictures"))
    }

    private func show(_ index: Int) {
        open(index, items.map { loaded[$0.id]?.item ?? $0 })
    }
}

/// Preserve the file rows in order, replacing the first picture row with one gallery for the message.
struct OCInlineAttachments: View {
    let api: OCAPI
    let files: [OCMessageAttachment]
    var deleteMessage: OCDeleteMessageButton? = nil
    let openPictures: (Int, [OCMediaItem]) -> Void
    let openFile: (OCMessageAttachment) -> Void

    var body: some View {
        let pictures = files.map(OCMediaItem.attachment).filter(\.isPicture)
        ForEach(files) { file in
            let item = OCMediaItem.attachment(file)
            if !item.isPicture {
                OCMediaButton(api: api, item: item) { openFile(file) }
                    .messageDeleteMenu(deleteMessage)
            } else if item.id == pictures.first?.id {
                OCPictureGroup(api: api, items: pictures, wideSingle: false, open: openPictures)
                    .messageDeleteMenu(deleteMessage)
            }
        }
    }
}

private struct OCPictureTiles: Layout {
    let side: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        OCPictureShape.size(4 / 3, inside: min(side, proposal.width ?? side))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, tile) in zip(subviews, OCPictureShape.tiles(count: subviews.count, size: bounds.size)) {
            subview.place(at: CGPoint(x: bounds.minX + tile.minX, y: bounds.minY + tile.minY),
                          proposal: ProposedViewSize(tile.size))
        }
    }
}

private struct OCPictureShapeKey: LayoutValueKey {
    static let defaultValue: CGFloat = 4 / 3
}

private struct OCPictureRows: Layout {
    private func frames(_ proposal: ProposedViewSize, _ subviews: Subviews) -> [CGRect] {
        let width = proposal.width ?? 470
        return OCPictureShape.rows(subviews.map { $0[OCPictureShapeKey.self] }, width: min(470, max(40, width.isFinite ? width : 470)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(proposal, subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(proposal, subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }
}

/// The shapes of pictures and the heights of pieces this device has shown, so their places are right before they load again.
@MainActor
enum OCPictureShapes {
    private static let key = "unbound.pictureShapes"
    private static var kept = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]

    static func known(_ id: String) -> CGFloat? { kept[id].map { CGFloat($0) } }

    static func keep(_ shape: CGFloat, for id: String) {
        guard kept[id] != Double(shape) else { return }
        if kept.count >= 500 { kept.removeAll() }
        kept[id] = Double(shape)
        UserDefaults.standard.set(kept, forKey: key)
    }
}

// MARK: Opened

struct OCPaneButtons: View {
    let pane: OCArtifactPane

    var body: some View {
        expand
        close
    }

    @ViewBuilder var expand: some View {
        if let expanded = pane.expanded {
            Button(expanded.wrappedValue ? "Leave the full window" : "Fill the window",
                   systemImage: expanded.wrappedValue ? "arrow.down.right.and.arrow.up.left"
                       : "arrow.up.left.and.arrow.down.right") { expanded.wrappedValue.toggle() }
                .accessibilityIdentifier("artifacts.detail.expand")
        }
    }

    var close: some View {
        Button("Close", systemImage: "xmark", action: pane.close)
            .accessibilityIdentifier("artifacts.detail.close")
    }
}

/// The title and buttons above a picture or drawing that is open.
private struct OCOpenedBar: ViewModifier {
    let title: String
    let file: OCMediaFile?
    let pane: OCArtifactPane
    @State private var saving = false
    @State private var failed = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(macOS)
            .modifier(OCMacPage(title: title) {} actions: {
                share
                Button("Save", systemImage: "square.and.arrow.down") { saving = true }.disabled(file == nil)
                OCPaneButtons(pane: pane)
            })
            #else
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { OCPaneButtons(pane: pane).expand }
                ToolbarItem(placement: .primaryAction) { share }
                OCFinishToolbarItem { OCPaneButtons(pane: pane).close }
            }
            #endif
            .fileExporter(isPresented: $saving, document: file.map(OCMediaDocument.init),
                          contentType: file.flatMap { UTType(filenameExtension: $0.url.pathExtension) } ?? .data,
                          defaultFilename: file?.url.lastPathComponent) { if case .failure = $0 { failed = true } }
            .alert("Couldn’t save this", isPresented: $failed) { Button("OK") {} }
            .ocHiddenInAppSwitcher()
    }

    @ViewBuilder private var share: some View {
        if let file {
            ShareLink(item: file.url) { Label("Share", systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("opened.share")
        }
    }
}

struct OCOpenedPictures: View {
    let api: OCAPI
    let items: [OCMediaItem]
    let pane: OCArtifactPane
    private let start: Int
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: ScrollPosition
    @State private var shared: (index: Int, file: OCMediaFile)?
    @State private var zoomedPage: Int?
    #if os(macOS)
    @FocusState private var focused: Bool
    #endif

    init(api: OCAPI, items: [OCMediaItem], start: Int, pane: OCArtifactPane) {
        (self.api, self.items, self.pane) = (api, items, pane)
        let firstPage = items.indices.contains(start) ? start : 0
        self.start = firstPage
        _position = State(initialValue: ScrollPosition(id: firstPage, anchor: .center))
    }

    private var index: Int { position.viewID(type: Int.self) ?? start }

    private var keyboardPaging: ((Int) -> Void)? {
        guard items.count > 1 else { return nil }
        return move
    }

    var body: some View {
        VStack(spacing: 0) {
            if items.count > 1 {
                pager
                Text("\(index + 1) of \(items.count)")
                    .font(.footnote.monospacedDigit()).foregroundStyle(palette.muted)
                    .padding(.vertical, 12)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: move(1)
                        case .decrement: move(-1)
                        @unknown default: break
                        }
                    }
            } else if !items.isEmpty {
                page(0)
            }
        }
        .background(palette.background)
        .modifier(OCOpenedBar(title: items.isEmpty ? "" : items[index].pictureTitle,
                              file: shared?.index == index ? shared?.file : nil, pane: pane))
        .ocOnEscape(moveByArrow: keyboardPaging, coversEditor: pane.expanded?.wrappedValue != false,
                    physicalEscape: true, perform: pane.leave)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("opened.pictures")
    }

    private var pager: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(items.indices, id: \.self) { pageIndex in
                    page(pageIndex)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .accessibilityHidden(pageIndex != index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne, anchor: .leading))
        // Pages have equal widths, so the fitted start is the same fraction of the scrollable width.
        .defaultScrollAnchor(UnitPoint(x: CGFloat(start) / CGFloat(items.count - 1), y: 0), for: .initialOffset)
        .scrollPosition($position, anchor: .center)
        .scrollDisabled(zoomedPage == index)
        .onScrollPhaseChange { previous, phase, context in
            guard phase == .idle, previous == .interacting || previous == .decelerating else { return }
            let geometry = context.geometry
            if let page = OCPictureSnap.correction(at: geometry.contentOffset.x + geometry.contentInsets.leading,
                                                   contentWidth: geometry.contentSize.width, count: items.count) {
                withAnimation(reduceMotion ? nil : .default) { position.scrollTo(id: page, anchor: .leading) }
            }
        }
        #if os(macOS)
        .focusable()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: pane.expanded?.wrappedValue) { _, expanded in
            if expanded == true { focused = true }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            move(press.key == .leftArrow ? -1 : 1)
            return .handled
        }
        #endif
    }

    private func page(_ page: Int) -> some View {
        OCOpenedPicturePage(api: api, item: items[page], pages: items.count > 1, selected: index == page) { file in
            if index == page { shared = file.map { (page, $0) } }
        } zoomChanged: { zoomed in
            if zoomed { zoomedPage = page }
            else if zoomedPage == page { zoomedPage = nil }
        }
    }

    private func move(_ step: Int) {
        let target = index + step
        guard items.indices.contains(target) else { return }
        withAnimation(reduceMotion ? nil : .default) {
            zoomedPage = nil
            position.scrollTo(id: target, anchor: .center)
        }
    }
}

/// Only the page strip's own width defines a page boundary. The window and pane include other chrome.
enum OCPictureSnap {
    static func correction(at offset: CGFloat, contentWidth: CGFloat, count: Int) -> Int? {
        guard count > 1, contentWidth.isFinite, contentWidth > 0, offset.isFinite else { return nil }
        let width = contentWidth / CGFloat(count)
        let page = Int(min(CGFloat(count - 1), max(0, (offset / width).rounded())))
        // Don't start another animation when the native target already landed at this page.
        return abs(offset - CGFloat(page) * width) > 0.5 ? page : nil
    }
}

private extension OCMediaItem {
    var pictureTitle: String {
        if case .project(let picture) = self, !picture.name.isEmpty { return picture.name }
        return filename
    }
}

private struct OCOpenedPicturePage: View {
    let api: OCAPI
    let item: OCMediaItem
    let pages: Bool
    let selected: Bool
    let fileChanged: (OCMediaFile?) -> Void
    let zoomChanged: (Bool) -> Void
    @State private var shown: (file: OCMediaFile, image: CGImage)?
    @State private var zoomed = false
    @State private var problem: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let shown {
                OCWholePicture(image: shown.image, size: CGSize(width: shown.image.width, height: shown.image.height),
                               label: item.pictureTitle, selected: selected, pagingZoomChanged: pages ? { zoomed = $0 } : nil)
            } else if let problem {
                ContentUnavailableView {
                    Label("Couldn’t open this picture", systemImage: "photo")
                } description: {
                    Text(verbatim: problem)
                } actions: {
                    Button("Try again") { attempt += 1 }.buttonStyle(.bordered)
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) { await load() }
        .onChange(of: selected ? shown?.file : nil, initial: true) { _, file in
            if selected { fileChanged(file) }
        }
        .onChange(of: selected && zoomed, initial: true) { _, zoomed in zoomChanged(zoomed) }
        .onDisappear { if zoomed { zoomChanged(false) } }
    }

    private func load() async {
        problem = nil
        guard shown == nil else { return }
        do {
            let file = try await item.load(api: api)
            guard let image = await OCMediaThumbnails.read(file, longest: 2_400) else {
                throw OCError("This picture can’t be read.")
            }
            try Task.checkCancellation()
            shown = (file, image)
        } catch {
            if !Task.isCancelled { problem = OCServerSelection.explain(error) }
        }
    }
}

struct OCOpenedDrawing: View {
    let drawing: OCDrawing
    let pane: OCArtifactPane
    @Environment(\.duetPalette) private var palette
    @State private var file: OCMediaFile?
    @State private var page: WKWebView?
    @State private var failed = false

    private var title: String { drawing.title ?? (drawing.runs ? "Interactive piece" : "Drawing") }
    private var filename: String {
        let clean = title.filter { $0.isLetter || $0.isNumber || " -_".contains($0) }.trimmingCharacters(in: .whitespaces)
        return (clean.isEmpty ? "Drawing" : String(clean.prefix(80))) + (drawing.runs ? ".html" : ".png")
    }

    private struct Sitting: Equatable {
        let page: ObjectIdentifier?
        let style: OCPageStyle
    }

    var body: some View {
        let style = OCPageStyle(palette, runs: drawing.runs, margin: drawing.runs ? 20 : 0)
        Group {
            if failed {
                ContentUnavailableView {
                    Label(drawing.runs ? "Couldn’t open this piece" : "Couldn’t open this drawing", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("Try again") { failed = false }.buttonStyle(.bordered)
                }
            } else if drawing.runs {
                view(style)
            } else {
                view(style).aspectRatio(drawing.shape, contentMode: .fit).padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.surface)
        .modifier(OCOpenedBar(title: title, file: file, pane: pane))
        .task(id: Sitting(page: page.map { ObjectIdentifier($0) }, style: style)) { await export(style) }
        .onDisappear { page = nil }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("opened.drawing")
    }

    private func view(_ style: OCPageStyle) -> some View {
        OCArtifactPage(path: "drawing.html", html: Data(drawing.markup.utf8), read: ocNoFiles,
                       onReady: { page = $0 }, onFailure: {
                           (page, file, failed) = (nil, nil, true)
                       }, style: style)
            .opacity(page == nil ? 0 : 1)
            .accessibilityLabel(drawing.detail ?? title)
    }

    /// A drawing is shared as a picture. A working piece is shared as a page that opens in any browser.
    private func export(_ style: OCPageStyle) async {
        guard page != nil else { return }
        if drawing.runs {
            let html = OCArtifactSandbox.page(Data(drawing.markup.utf8), style: style)
            file = try? OCMediaFile(filename: filename, bytes: html)
            return
        }
        guard let bytes = await Self.png(drawing, style: style), !Task.isCancelled else { return }
        file = try? OCMediaFile(filename: filename, bytes: bytes)
    }

    static func png(_ drawing: OCDrawing, style: OCPageStyle) async -> Data? {
        let size = drawing.exportSize
        let bounds = CGRect(origin: .zero, size: size)
        // Give WebKit the whole drawing at a bounded size with the same page rules as the preview.
        let (results, ready) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let artifact = OCArtifactPage(path: "drawing.html", html: Data(drawing.markup.utf8), read: ocNoFiles,
                                      onReady: { _ in _ = ready.yield(true) },
                                      onFailure: { _ = ready.yield(false) }, style: style)
        let coordinator = artifact.makeCoordinator()
        let view = artifact.makeWebView(coordinator)
        view.frame = bounds
        defer { ready.finish(); coordinator.end(view) }
        var loads = results.makeAsyncIterator()
        guard await loads.next() == true, !Task.isCancelled else { return nil }
        let fitted = try? await view.callAsyncJavaScript("""
        const svg = document.querySelector('svg');
        if (!svg) return false;
        svg.style.setProperty('width', width, 'important');
        svg.style.setProperty('height', height, 'important');
        await document.fonts.ready;
        return true;
        """, arguments: ["width": "\(Int(size.width))px", "height": "\(Int(size.height))px"], in: nil, contentWorld: .defaultClient)
        guard fitted as? Bool == true else { return nil }
        let config = WKPDFConfiguration()
        config.rect = bounds
        guard !Task.isCancelled, let pdf = try? await view.pdf(configuration: config),
              !Task.isCancelled, let provider = CGDataProvider(data: pdf as CFData),
              let document = CGPDFDocument(provider), let drawingPage = document.page(at: 1),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.concatenate(drawingPage.getDrawingTransform(.mediaBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(drawingPage)
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
