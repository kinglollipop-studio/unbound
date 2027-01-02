import SwiftUI

/// Something in a conversation that was just opened or folded, and where it is.
struct OCOpenedPart: Equatable {
    static let space = "conversation"
    static let margin: CGFloat = 12

    var id = UUID()
    let open: Bool
    /// Nobody tapped it, so it may never move someone who is reading elsewhere.
    let byItself: Bool
    let minY: CGFloat
    let maxY: CGFloat
    /// Where it was before the conversation around it changed, for something that keeps its place.
    var was: ClosedRange<CGFloat>?
    /// Someone types at its end, which matters more than its first line when both don't fit.
    var typesAtEnd = false
    /// It keeps its place for as long as it is open.
    var stays = false
    /// A card that waits for an answer. It is read from its first line, so that shows whenever not all of it fits.
    var card: Card?

    enum Card: Equatable {
        /// It came by itself, so it only moves someone who is at the end and hasn't touched the conversation since.
        case arrived(String)
        /// The person went on to its next question.
        case turned
    }

    /// Where a card is seen best. Nil when it can stay where it is.
    func cardOffset(top: CGFloat, viewport: CGFloat) -> CGFloat? {
        let height = maxY - minY
        // One that only just fits sits in the middle of the room there is.
        let margin = height > viewport ? Self.margin : min(Self.margin, (viewport - height) / 2)
        let first = max(0, minY - margin)
        if height <= viewport, !fits(viewport) { return abs(first - top) > 1 ? first : nil }
        guard fits(viewport) else { return abs(first - top) > 1 ? first : nil }
        if first < top - 1 { return first }
        return offset(top: top, viewport: viewport)
    }

    /// Something that moved is only followed by a reader who had it in view.
    func wasInView(top: CGFloat, viewport: CGFloat) -> Bool {
        was.map { $0.lowerBound < top + viewport && $0.upperBound > top } ?? true
    }

    func fits(_ viewport: CGFloat) -> Bool { maxY - minY + 2 * Self.margin <= viewport }

    /// Whether something that opened by itself may pull a conversation that rests at its end up to its first line.
    /// Only the newest thing may, and only the first time. Otherwise opening the chat would leave its end every time.
    func mayPull(content: CGFloat, viewport: CGFloat, arrived: Date, shown: Date) -> Bool {
        !fits(viewport) && content - maxY < 48 && arrived > shown
    }

    /// The smallest move that shows all of it, but never past its first line, except for someone who types at its end.
    /// Nil when it can stay where it is.
    func offset(top: CGFloat, viewport: CGFloat) -> CGFloat? {
        let hidden = maxY + Self.margin - (top + viewport)
        let room = minY - Self.margin - top
        let move = typesAtEnd ? hidden : min(hidden, room)
        return move > 1 ? top + move : nil
    }
}

/// Maps a surviving line, not the viewport origin, through a long output fold.
struct OCStepOutputFold {
    enum Control { case top, bottom }

    let start: CGFloat
    let textStart: CGFloat?
    let end: CGFloat
    let previewHeight: CGFloat?

    func offset(top: CGFloat, viewport: CGFloat, content: CGFloat, from control: Control) -> CGFloat {
        let previewStart = start - OCOpenedPart.margin
        // The native scroll view clamps again against the actual collapsed content height.
        guard let textStart, let previewHeight, textStart > start, previewHeight > 0,
              textStart + previewHeight <= end else {
            return max(0, min(previewStart, content - viewport))
        }
        let bottom = top + viewport
        let removed = end - start - previewHeight
        let seesPreview = bottom > textStart && top < textStart + previewHeight
        let seesAfter = bottom > end
        let target: CGFloat
        if seesPreview, control == .top || !seesAfter {
            target = top - (textStart - start)
        } else if seesAfter {
            // The footer and everything after it move by the full change in height.
            target = top - removed
        } else if bottom <= start {
            target = top
        } else {
            // The words in view were removed. Show the start of the remaining preview.
            target = previewStart
        }
        return max(0, min(target, content - removed - viewport))
    }
}

/// Lets anything that folds tell the conversation around it. A plain object, so
/// passing it down never redraws a message.
@MainActor
final class OCOpenedParts {
    /// Code-block receipts belong to the transcript, not to the views replaced during a stream.
    let copyFeedback = OCCopyFeedback()
    /// Called just before a tap changes the height of something.
    var willChange: (() -> Void)?
    var changed: ((OCOpenedPart) -> Void)?
    /// A disappearing bubble releases its own hold, not another picker’s hold.
    private var reactionPickers: Set<UUID> = []
    var choosing: Bool { !reactionPickers.isEmpty }
    func setReactionPicker(_ id: UUID, open: Bool) {
        if open { reactionPickers.insert(id) }
        else { reactionPickers.remove(id) }
    }
    /// Move and fold together so the row needn't stay on screen to report its new geometry.
    var foldOutput: ((OCStepOutputFold, OCStepOutputFold.Control, () -> Void) -> Void)?
    /// Opens a file a reply links to, by the path the reply gave.
    var openFile: ((String) -> Void)?
    /// Opens a Google Drive link in a reply inside Unbound. False leaves it to the system.
    var openDrive: ((URL) -> Bool)?
    /// Handles only native reader links on the paired server.
    var openArtifact: ((URL, String?, OCArtifactItem.Delivery?) -> Bool)?
    var openMockup: ((OCArtifactItem) -> Void)?
    /// Brings a suggestion card that just opened into view, once for the tap that opened it.
    var revealProposal: ((String, CGRect) -> Void)?
}

extension EnvironmentValues {
    @Entry var ocOpenedParts: OCOpenedParts?
    @Entry var ocArtifactDelivery: OCArtifactItem.Delivery?
}

private struct OCKeepsInView: ViewModifier {
    let open: Bool
    let byItself: Bool
    let arrives: Bool
    let stays: Bool
    let typesAtEnd: Bool
    var permitsChange: (() -> Bool)?
    @Environment(\.ocOpenedParts) private var parts
    /// Only for the moment after a change, or for as long as it is open when it keeps its place.
    @State private var measuring = false

    func body(content: Content) -> some View {
        content
            .background {
                if measuring {
                    Color.clear.onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named(OCOpenedPart.space))
                    } action: { old, frame in
                        measuring = open && stays
                        parts?.changed?(OCOpenedPart(open: open, byItself: byItself, minY: frame.minY, maxY: frame.maxY,
                                                     was: old == frame ? nil : old.minY...old.maxY,
                                                     typesAtEnd: typesAtEnd, stays: stays))
                    }
                }
            }
            .onChange(of: open, initial: byItself || arrives) { old, new in
                guard permitsChange?() ?? true else { return }
                // Something that kept its place has nothing to fold, so its end moves nothing.
                if stays, !new { measuring = false } else if parts != nil, old != new || new { measuring = true }
            }
    }
}

/// Reports a suggestion card's place when it opens; the conversation reveals it only if a tap left a token.
private struct OCProposalReveal: ViewModifier {
    let id: String
    @Environment(\.ocOpenedParts) private var parts
    @State private var measuredID: String?

    func body(content: Content) -> some View {
        content.background {
            if measuredID != id {
                Color.clear.onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(OCOpenedPart.space))
                } action: { _, frame in
                    guard measuredID != id, frame.height > 0 else { return }
                    measuredID = id
                    parts?.revealProposal?(id, frame)
                }
            }
        }
    }
}

/// A card that changes what it shows, like the next question. It keeps its place in view while its height settles.
private struct OCTurnsInView<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.ocOpenedParts) private var parts
    @State private var measuring = false
    @State private var changes = 0

    func body(content: Content) -> some View {
        content
            .background {
                if measuring {
                    Color.clear.onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named(OCOpenedPart.space))
                    } action: { frame in
                        parts?.changed?(OCOpenedPart(open: true, byItself: false, minY: frame.minY, maxY: frame.maxY, card: .turned))
                    }
                }
            }
            .onChange(of: value) {
                guard let parts else { return }
                parts.willChange?()
                measuring = true
                changes += 1
            }
            .task(id: changes) {
                guard measuring, (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
                measuring = false
            }
    }
}

private struct OCArrivesInView: ViewModifier {
    let id: String
    let visible: Bool
    @Environment(\.ocOpenedParts) private var parts
    @State private var measuring = false

    func body(content: Content) -> some View {
        content
            .background {
                if measuring {
                    Color.clear.onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named(OCOpenedPart.space))
                    } action: { frame in
                        parts?.changed?(OCOpenedPart(open: true, byItself: true, minY: frame.minY, maxY: frame.maxY,
                                                     card: .arrived(id)))
                    }
                }
            }
            .task(id: visible) {
                measuring = visible
                // Its details and pictures can come a moment later.
                guard visible, (try? await Task.sleep(for: .seconds(3))) != nil else { return }
                measuring = false
            }
    }
}

#if os(iOS)
/// Waits for the keyboard to settle under a card's field, then keeps the whole field and its buttons in view.
private struct OCKeepsTypingInView: ViewModifier {
    let typing: Bool
    @State private var settled = false

    func body(content: Content) -> some View {
        content
            .task(id: typing) {
                guard typing else { settled = false; return }
                guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                settled = true
            }
            .ocKeepsInView(open: settled, stays: true, typesAtEnd: typing)
    }
}
#endif

extension View {
    /// Keeps a card's field and buttons above the keyboard once typing settles there.
    @ViewBuilder func ocKeepsTypingInView(_ typing: Bool) -> some View {
        #if os(iOS)
        modifier(OCKeepsTypingInView(typing: typing))
        #else
        self
        #endif
    }

    /// Brings a card back into view after it turned to something else.
    func ocTurnsInView<Value: Equatable>(_ value: Value) -> some View { modifier(OCTurnsInView(value: value)) }

    /// Shows a card that just came from its first line when not all of it fits.
    func ocArrivesInView(_ id: String, visible: Bool) -> some View { modifier(OCArrivesInView(id: id, visible: visible)) }

    /// Reports a suggestion card's place when it opens, so the tap that opened it can reveal it once.
    func ocProposalReveal(_ id: String) -> some View { modifier(OCProposalReveal(id: id)) }

    /// Moves the conversation along when this opens, so what opened is in view.
    /// `arrives` is for a card that a tap adds, which is open from its first moment.
    /// `stays` keeps it in view while it grows or something above it moves it.
    func ocKeepsInView(open: Bool, byItself: Bool = false, arrives: Bool = false, stays: Bool = false,
                       typesAtEnd: Bool = false, permitsChange: (() -> Bool)? = nil) -> some View {
        modifier(OCKeepsInView(open: open, byItself: byItself, arrives: arrives, stays: stays,
                               typesAtEnd: typesAtEnd, permitsChange: permitsChange))
    }
}

/// A page that moves along with whatever is opened in it. The conversation does this itself,
/// because it also follows new replies.
struct OCOpeningScrollView<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var parts = OCOpenedParts()
    @State private var visible = OCVisiblePart()
    @State private var position = ScrollPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            content
                .coordinateSpace(.named(OCOpenedPart.space))
                .environment(\.ocOpenedParts, parts)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: OCVisiblePart.Area.self) { geometry in
            let insets = geometry.contentInsets
            return OCVisiblePart.Area(top: (geometry.contentOffset.y + insets.top).rounded(),
                                      height: (geometry.visibleRect.height - insets.top - insets.bottom).rounded(),
                                      content: geometry.contentSize.height)
        } action: { _, area in
            visible.area = area
        }
        .onAppear {
            parts.foldOutput = { fold, control, collapse in
                let area = visible.area
                guard area.height > 0 else { collapse(); return }
                let target = fold.offset(top: area.top, viewport: area.height, content: area.content, from: control)
                var change = Transaction()
                change.scrollContentOffsetAdjustmentBehavior = .disabled
                withTransaction(change) {
                    position.scrollTo(y: target)
                    collapse()
                }
            }
            parts.changed = { part in
                guard part.open, visible.area.height > 0,
                      part.wasInView(top: visible.area.top, viewport: visible.area.height),
                      let place = part.offset(top: visible.area.top, viewport: visible.area.height) else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { position.scrollTo(y: place) }
            }
        }
        .onDisappear {
            parts.changed = nil
            parts.foldOutput = nil
        }
    }
}

/// Changes with every scroll, so nothing on screen may depend on it.
@MainActor
private final class OCVisiblePart {
    struct Area: Equatable {
        let top: CGFloat
        let height: CGFloat
        let content: CGFloat
    }

    var area = Area(top: 0, height: 0, content: 0)
}
