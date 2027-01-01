import SwiftUI

/// Logical reading lines keep their old comment anchors. A list of whole
/// Markdown blocks is not enough: one prose block can contain many list items.
struct OCMarkdownLayout: Sendable {
    enum Content: Sendable {
        case title
        case block(OCTranscriptBlock)
        case line(OCReadingLine, lead: Bool)
        case tableRow(Table, bodyIndex: Int?)
    }

    struct Table: Sendable {
        // Small tables keep their exact intrinsic sizing. Larger tables can't
        // give every cell a view just to decide widths that all rows share.
        static let lazyThreshold = 100
        let source: OCTranscriptTable
        let block: Int
        let columnLengths: [Int]
        let headerLabels: [String]

        var anchor: String { String(block) }
        var headerID: String { "\(block).table.header" }

        init(_ source: OCTranscriptTable, block: Int) {
            self.source = source
            self.block = block
            func length(_ words: String) -> Int {
                return words.split(whereSeparator: \.isNewline).map(\.count).max() ?? 0
            }
            headerLabels = source.header.map { String(OCTranscriptBlock.styled($0).characters) }
            var lengths = headerLabels.map(length)
            let sample = min(source.rows.count, 16)
            for index in 0..<sample {
                let row = source.rows[index * (source.rows.count - 1) / max(1, sample - 1)]
                for column in lengths.indices {
                    let words = String(OCTranscriptBlock.styled(row[column]).characters)
                    lengths[column] = max(lengths[column], length(words))
                }
            }
            columnLengths = lengths
        }

        func rowID(_ row: Int) -> String { "\(block).table.\(row)" }

        func part(path: String) -> OCArtifactPart {
            .init(kind: .part, quote: "", place: "which is table \(block + 1) from the top", path: path, anchor: anchor)
        }

        func migrate(_ old: OCMarkdownPlace) -> OCMarkdownPlace {
            // An older checkpoint measured the table as one view, not its
            // rows. Keep its approximate progress; new checkpoints name rows.
            guard old.offset.isFinite, old.height.isFinite, old.height > 0 else {
                return .init(anchor: headerID, offset: 0, height: 0)
            }
            if old.offset <= 0 { return .init(anchor: headerID, offset: old.offset, height: old.height) }
            let position = min(1, old.offset / old.height) * Double(source.rows.count + 1)
            let row = min(source.rows.count - 1, Int(position) - 1)
            return .init(anchor: row >= 0 ? rowID(row) : headerID, offset: 0, height: 0)
        }
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let content: Content

        var inTable: Table? {
            if case .tableRow(let table, _) = content { return table }
            return nil
        }

        var endsBlock: Bool {
            if case .tableRow(let table, let index) = content {
                return index == table.source.rows.indices.last
            }
            return true
        }

        func part(path: String) -> OCArtifactPart? {
            func text(_ kind: OCArtifactPart.Kind, _ words: String) -> OCArtifactPart {
                .init(kind: kind, quote: String(OCTranscriptBlock.styled(words).characters), path: path, anchor: id)
            }
            switch content {
            case .title: return nil
            case .line(let line, _): return text(line.marker == nil ? .paragraph : .item, line.text)
            case .tableRow(let table, let index): return index == nil ? table.part(path: path) : nil
            case .block(let block):
                switch block {
                case .heading(_, let words): return text(.heading, words)
                case .item(_, _, let words): return text(.item, words)
                case .quote(let words): return text(.quote, words)
                case .code(_, let words): return .init(kind: .code, quote: words, path: path, anchor: id)
                case .table, .drawing:
                    guard let index = Int(id) else { return nil }
                    if case .table = block {
                        return .init(kind: .part, quote: "", place: "which is table \(index + 1) from the top", path: path, anchor: id)
                    }
                    return .init(kind: .drawing, quote: "", place: "which is block \(index + 1) from the top", path: path, anchor: id)
                case .pictures(let pictures):
                    return .init(kind: .picture, quote: pictures.map(\.path).joined(separator: ", "), path: path, anchor: id)
                case .rule, .prose: return nil
                }
            }
        }
    }

    let rows: [Row]
    let anchors: Set<String>
    private let largeTables: [String: Table]

    func anchor(for part: OCArtifactPart, in path: String) -> String? {
        let id = largeTables[part.anchor]?.headerID ?? part.anchor
        guard part.path == path, let row = rows.first(where: { $0.id == id }),
              let candidate = row.part(path: path), part.sits(on: candidate) else { return nil }
        return row.id
    }

    func currentPlace(_ saved: OCMarkdownPlace) -> OCMarkdownPlace {
        if let table = largeTables[saved.anchor] { return table.migrate(saved) }
        guard !anchors.contains(saved.anchor) else { return saved }
        let pieces = saved.anchor.split(separator: ".")
        guard pieces.count == 3, pieces[1] == "table" else { return saved }
        let rowNumber = Int(pieces[2])
        guard pieces[2] == "header" || rowNumber.map({ $0 >= 0 }) == true else { return saved }
        let blockID = String(pieces[0])
        if let table = largeTables[blockID], let last = table.source.rows.indices.last {
            return .init(anchor: table.rowID(last), offset: 0, height: 0)
        }
        guard let row = rows.first(where: { $0.id == blockID }), case .block(.table(let table)) = row.content else { return saved }
        let index = rowNumber.map { $0 >= table.rows.count ? table.rows.count : $0 + 1 } ?? 0
        return .init(anchor: blockID, offset: Double(index), height: Double(table.rows.count + 1))
    }

    init(_ text: String) {
        let blocks = OCTranscriptBlock.parse(text)
        let lead = OCMarkdownPage.opening(blocks)
        var rows: [Row] = []
        var tables: [String: Table] = [:]
        if !blocks.contains(where: { if case .heading(1, _) = $0 { true } else { false } }) {
            rows.append(.init(id: "title", content: .title))
        }
        for (index, block) in blocks.enumerated() {
            if case .prose(let text) = block {
                for (lineIndex, line) in OCReadingLine.parse(text).enumerated() {
                    rows.append(.init(id: "\(index).\(lineIndex)",
                                      content: .line(line, lead: index == lead && lineIndex == 0)))
                }
            } else if case .table(let source) = block, source.rows.count >= Table.lazyThreshold {
                let table = Table(source, block: index)
                tables[table.anchor] = table
                rows.append(.init(id: table.headerID, content: .tableRow(table, bodyIndex: nil)))
                for row in source.rows.indices {
                    rows.append(.init(id: table.rowID(row), content: .tableRow(table, bodyIndex: row)))
                }
            } else {
                rows.append(.init(id: "\(index)", content: .block(block)))
            }
        }
        self.rows = rows
        anchors = Set(rows.map(\.id))
        largeTables = tables
    }
}

/// A saved pixel offset alone can refer to different text when a lazy stack
/// estimates distant heights or when the window changes width.
struct OCMarkdownPlace: Codable, Equatable, Sendable {
    let anchor: String
    let offset: Double
    let height: Double

    func offset(in measuredHeight: CGFloat) -> CGFloat {
        guard offset.isFinite, height.isFinite, height > 0 else { return 0 }
        // Positive offsets are inside a wrapped line. A negative offset is
        // the space in front of it and should not grow when the text wraps.
        return offset <= 0 ? CGFloat(offset) : min(max(0, measuredHeight - 1), CGFloat(offset / height) * measuredHeight)
    }
}

/// Supplies explicit phase events to the hosted reader test without posting
/// trackpad or mouse events into somebody else's desktop.
@MainActor @Observable final class OCMarkdownScrollPhaseDriver {
    var phase: ScrollPhase = .idle
    /// Follow the rules of a phone or iPad.
    @ObservationIgnored var touches = false
    @ObservationIgnored var handled: ScrollPhase = .idle
}

struct OCArtifactMarkdownReader: View {
    let layout: OCMarkdownLayout
    let title: String
    let path: String
    let tone: OCArtifactTone?
    let truncated: Bool
    let place: OCPagePlace

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var appPhase
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @Environment(OCMarkdownScrollPhaseDriver.self) private var phaseDriver: OCMarkdownScrollPhaseDriver?
    @State private var position = ScrollPosition(idType: String.self)
    @State private var scroll = Tracking()

    var body: some View {
        GeometryReader { viewport in
            let width = viewport.size.width
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if truncated {
                        Text("Showing the first 512 KiB").font(.caption).foregroundStyle(palette.muted).padding(.bottom, 12)
                    }
                    OCMarkdownPage(text: "", title: title, path: path, tone: tone, prepared: layout,
                                   width: OCMarkdownPage.readingWidth(width)) { id, frame in
                        // A row can tell its new place before the page hears of its own new width.
                        resize(to: width)
                        measure(id, frame)
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: 660, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, tone == nil ? 24 : 28).padding(.bottom, tone == nil ? 24 : 32)
                .frame(maxWidth: .infinity)
                .coordinateSpace(.named(Self.contentSpace))
            }
            .coordinateSpace(.named(Self.viewportSpace))
            .scrollPosition($position, anchor: .top)
            .onScrollGeometryChange(for: Double.self) { geometry in
                Double(max(0, geometry.contentOffset.y + geometry.contentInsets.top).rounded())
            } action: { _, offset in
                scroll.pixelOffset = offset
                checkpoint()
            }
            .onScrollPhaseChange { _, phase in
                if phaseDriver == nil { scrollPhaseChanged(phase) }
            }
            .onChange(of: phaseDriver?.phase) { _, phase in
                guard let phase else { return }
                scrollPhaseChanged(phase)
                phaseDriver?.handled = phase
            }
            .onChange(of: width, initial: true) { _, width in resize(to: width) }
            .onChange(of: appPhase) { old, phase in appPhaseChanged(from: old, to: phase) }
            .onChange(of: comments?.part, initial: true) { _, part in
                guard comments?.editing != nil, let part, let id = layout.anchor(for: part, in: path),
                      scroll.isRestoring || !scroll.visible(id) else { return }
                jumpToComment(id)
            }
            .onAppear {
                let tracking = scroll
                place.readMarkdown = { [weak tracking] in
                    guard let tracking, !tracking.isRestoring else { return nil }
                    return tracking.visiblePlace
                }
            }
            .onDisappear { scroll.cancelRestore() }
        }
        .background {
            if let tone { Color(duetHex: tone.colors(night: scheme == .dark).paper).ignoresSafeArea() }
        }
    }

    nonisolated static let contentSpace = "artifact-markdown-content"
    nonisolated static let viewportSpace = "artifact-markdown-viewport"

    struct Frame: Equatable, Sendable {
        let viewport: CGRect
        let viewportSize: CGSize
        let contentY: CGFloat
        let contentHeight: CGFloat

        var visible: Bool { viewport.maxY > 0 && viewport.minY < viewportSize.height }
    }

    private func resize(to width: CGFloat) {
        guard scroll.width != width else { return }
        let saved = (scroll.deferred ?? scroll.pending ?? place.markdown).map(layout.currentPlace)
        let initial = scroll.width == nil
        scroll.width = width
        scroll.arriving = initial && saved == nil
        if let comment = scroll.commentTarget {
            jumpToComment(comment)
        } else if let saved, layout.anchors.contains(saved.anchor) {
            if scroll.isScrolling {
                scroll.deferRestore(saved)
            } else {
                restore(saved)
            }
        } else if initial, !scroll.isScrolling, let fallback = place.nativeScroll, fallback.isFinite {
            position.scrollTo(y: fallback)
        }
    }

    /// Whether SwiftUI tells of every way a reader can scroll here. An old mouse wheel on a Mac isn't one of them.
    private var touches: Bool {
        if let phaseDriver { return phaseDriver.touches }
        #if os(macOS)
        return false
        #else
        return true
        #endif
    }

    /// While the app leaves, and for its app-switcher picture, iOS lays the page out again and can move it.
    /// The page is put back on the way in. A Mac window in the back can still be scrolled, so that isn't leaving.
    private func appPhaseChanged(from old: ScenePhase, to phase: ScenePhase) {
        let wasAway = scroll.away
        scroll.away = touches ? phase != .active : phase == .background
        guard wasAway, old == .background || !scroll.away, !scroll.isRestoring, !scroll.isScrolling,
              let saved = place.markdown.map(layout.currentPlace), layout.anchors.contains(saved.anchor) else { return }
        restore(saved)
    }

    private func scrollPhaseChanged(_ phase: ScrollPhase) {
        if phase == .idle { checkpoint() }
        let previous = scroll.phase
        scroll.phase = phase
        if scroll.moves { scroll.arriving = false }
        if phase == .tracking {
            if previous != .tracking { scroll.touchInterruptedRestore = scroll.isRestoring }
            if let target = scroll.pending { scroll.deferRestore(target) }
            return
        }
        // A touch alone does not move the reader. Tracking that started
        // before the resize also belongs to the original gesture.
        let newDrag = phase == .interacting && previous != .interacting
            && (previous != .tracking || scroll.touchInterruptedRestore)
        scroll.touchInterruptedRestore = false
        if newDrag {
            scroll.cancelRestore()
            checkpoint()
        } else if phase == .decelerating, let target = scroll.pending {
            // Momentum can be reported just after the resize callback started the jump.
            scroll.deferRestore(target)
        } else if phase == .idle, let target = scroll.deferred {
            restore(target)
        }
    }

    private func restore(_ target: OCMarkdownPlace) {
        scroll.cancelRestore()
        scroll.pending = target
        aim(again: true)
        hold()
    }

    private func jumpToComment(_ id: String) {
        scroll.cancelRestore()
        scroll.commentTarget = id
        scroll.arriving = true
        position.scrollTo(id: id, anchor: .center)
        hold()
    }

    /// A turning screen takes several sizes, and the scroll view can drop a move that comes together with one of them.
    /// So the line is held for a moment. Then the reader is where they were, or the target isn't there any more.
    private func hold() {
        scroll.holding = Task { @MainActor in
            for _ in 0..<25 {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                aim(again: true)
            }
            let reached = scroll.pending.flatMap(distance).map { abs($0) < 1 } == true
            scroll.cancelRestore()
            scroll.resting = reached ? scroll.pixelOffset : nil
            checkpoint()
        }
    }

    /// How far the page still has to move, once the target is on screen. Before that its frame is only an estimate.
    private func distance(to target: OCMarkdownPlace) -> CGFloat? {
        guard let frame = scroll.frames[target.anchor], frame.viewportSize == scroll.viewport, frame.visible else { return nil }
        return desired(target, at: frame) - (frame.contentY - frame.viewport.minY)
    }

    private func desired(_ target: OCMarkdownPlace, at frame: Frame) -> CGFloat {
        max(0, min(max(0, frame.contentHeight - frame.viewportSize.height), frame.contentY + target.offset(in: frame.viewport.height)))
    }

    /// Moves the page to its target. `again` repeats a move that had time to arrive and didn't.
    private func aim(again: Bool = false) {
        guard let target = scroll.pending else { return }
        guard let distance = distance(to: target), let frame = scroll.frames[target.anchor] else {
            guard again else { return }
            // The same request twice in a row would change nothing.
            scroll.jumps += 1
            position.scrollTo(id: target.anchor, anchor: scroll.jumps.isMultiple(of: 2) ? .init(x: 0.5, y: 0.001) : .top)
            return
        }
        let y = desired(target, at: frame)
        guard abs(distance) >= 1, again || scroll.asked.map({ abs($0 - y) >= 1 }) != false else { return }
        scroll.asked = y
        position.scrollTo(y: y)
    }

    private func measure(_ id: String, _ frame: Frame?) {
        scroll.frames[id] = frame
        if let frame {
            scroll.viewport = frame.viewportSize
            if scroll.commentTarget == id, frame.visible { scroll.cancelRestore() }
            if scroll.pending?.anchor == id { aim() }
        }
        checkpoint()
    }

    private func checkpoint() {
        guard scroll.width != nil, !scroll.isRestoring, !scroll.away else { return }
        // After the page was put back once, SwiftUI does so again at each new layout, and by the wrong safe area.
        // On a phone that comes just before a turn, and nobody has scrolled.
        guard !touches || scroll.moves || scroll.arriving else { return }
        if let offset = scroll.pixelOffset { place.nativeScroll = offset }
        // Turning the page there and back has to end at the very same line, so only the reader's own move picks another.
        if let resting = scroll.resting, let offset = scroll.pixelOffset, abs(resting - offset) < 1 { return }
        scroll.resting = nil
        if let visible = scroll.visiblePlace { place.markdown = visible }
    }

    /// ScrollPosition lives in view state, never in an observable model. The
    /// measurements do not invalidate the SwiftUI tree as the owner scrolls.
    @MainActor private final class Tracking {
        var width: CGFloat?
        var pixelOffset: Double?
        var frames: [String: Frame] = [:]
        /// The viewport the last row was measured in. A frame from another one is out of date.
        var viewport: CGSize?
        // Retain the pre-reflow row, not a measurement taken while the
        // resized reader is still moving.
        var deferred: OCMarkdownPlace?
        var pending: OCMarkdownPlace?
        var commentTarget: String?
        var holding: Task<Void, Never>?
        var asked: CGFloat?
        var jumps = 0
        /// Where the page came to rest after it was put back.
        var resting: Double?
        var phase: ScrollPhase = .idle
        var away = false
        var touchInterruptedRestore = false
        /// The page goes to a place whose line isn't known yet: a comment, or the start.
        var arriving = false

        /// The reader moves the page. A finger that only rests on it doesn't.
        var moves: Bool { phase == .interacting || phase == .decelerating || phase == .animating }
        var isScrolling: Bool { phase == .tracking || phase == .interacting || phase == .decelerating }
        var isRestoring: Bool { deferred != nil || pending != nil || commentTarget != nil }

        func visible(_ id: String) -> Bool { frames[id]?.visible == true }

        var visiblePlace: OCMarkdownPlace? {
            guard let first = frames.lazy.filter({ $0.value.visible && $0.value.viewportSize == self.viewport })
                .min(by: { $0.value.viewport.minY < $1.value.viewport.minY }) else { return nil }
            let rect = first.value.viewport
            return .init(anchor: first.key, offset: Double(-rect.minY), height: Double(rect.height))
        }

        func deferRestore(_ target: OCMarkdownPlace) {
            cancelRestore()
            deferred = target
        }

        func cancelRestore() {
            holding?.cancel()
            holding = nil
            asked = nil
            resting = nil
            deferred = nil
            pending = nil
            commentTarget = nil
        }
    }
}
