import SwiftUI
#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#elseif os(macOS)
import AppKit
#endif

/// Letters the app adds to a message, such as the status beside a pull request. They aren't in the message's own words.
struct OCAddedWords: TextAttribute {}

/// A letter of a message, as counted in its own words.
struct OCPressedPlace: Equatable {
    /// The block of a reply, and the cell when that block is a table.
    let part: IndexPath
    let paragraph: Int
    let offset: Int
}

/// Where a message was touched last. A plain object, so a touch never redraws the message.
@MainActor
final class OCPress {
    private(set) var key: String?
    private(set) var point = CGPoint.zero
    /// In the window, to keep the same words under the finger.
    private(set) var height: CGFloat = 0
    private var touched: ContinuousClock.Instant?
    private var touchAnchor: UnitPoint?
    private var frames: [String: () -> CGRect] = [:]
    var widths: [String: CGFloat] = [:]
    private var heights: [String: CGFloat] = [:]
    private var sideways: [String: OCSidewaysOffsets] = [:]
    var place: OCPressedPlace? { didSet { if place != oldValue { found?() } } }
    var found: (() -> Void)?

    func sideways(in key: String) -> OCSidewaysOffsets {
        if let known = sideways[key] { return known }
        let new = OCSidewaysOffsets()
        sideways[key] = new
        return new
    }

    func began(_ key: String, at point: CGPoint, height: CGFloat) {
        (self.key, self.point, self.height, place) = (key, point, height, nil)
        touched = .now
        if let width = widths[key], let measuredHeight = heights[key], width > 0, measuredHeight > 0,
           point.x.isFinite, point.y.isFinite {
            touchAnchor = UnitPoint(x: min(max(point.x / width, 0), 1), y: min(max(point.y / measuredHeight, 0), 1))
        } else {
            touchAnchor = nil
        }
    }

    func measure(_ size: CGSize, in key: String) {
        widths[key] = size.width
        heights[key] = size.height
    }

    /// Keeps the bubble's place on screen without redrawing it for every scroll.
    func remember(_ key: String, frame: @escaping () -> CGRect) {
        frames[key] = frame
    }

    /// Where the last touch pressed this view, as a fraction of its size then; otherwise the middle of what shows.
    func anchor(in key: String) -> UnitPoint? {
        if self.key == key, let touched, ContinuousClock.now - touched < .seconds(5), let touchAnchor {
            return touchAnchor
        }
        guard let frame = frames[key]?() else { return nil }
        return Self.visibleAnchor(of: frame, in: OCWindowBox.bounds)
    }

    /// The middle of the part of a bubble on screen, for a menu opened without a fresh touch on it.
    static func visibleAnchor(of frame: CGRect, in window: CGRect?) -> UnitPoint? {
        guard let window, window.width > 0, window.height > 0, !frame.isEmpty, !frame.isNull else { return nil }
        let visible = frame.intersection(window)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        return UnitPoint(x: min(max((visible.midX - frame.minX) / frame.width, 0), 1),
                         y: min(max((visible.midY - frame.minY) / frame.height, 0), 1))
    }

    /// A menu can also open without a touch. Its preview then starts at the beginning.
    func previewPosition(in key: String) -> CGFloat? {
        guard self.key == key, let touched, ContinuousClock.now - touched < .seconds(2),
              let height = heights[key], height > 0, height.isFinite, point.y.isFinite else { return nil }
        return min(1, max(0, point.y / height))
    }
}

/// The part of the window a bubble can be seen in, in SwiftUI's global coordinates.
@MainActor
enum OCWindowBox {
    static var bounds: CGRect? {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        return window.map { $0.convert($0.bounds, to: nil) }
        #elseif os(macOS)
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let content = window.contentView else { return nil }
        return CGRect(origin: .zero, size: content.bounds.size)
        #else
        return nil
        #endif
    }
}

/// Reads the bubble's place on screen only when a popover needs it.
struct OCFrameProbe: View {
    let keep: (@escaping () -> CGRect) -> Void

    var body: some View {
        GeometryReader { proxy in
            Color.clear.onAppear { keep { proxy.frame(in: .global) } }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The texts on screen, by the block they belong to.
private struct OCShownTexts: PreferenceKey {
    static var defaultValue: [Int: [Text.LayoutKey.AnchoredLayout]] { [:] }
    static func reduce(value: inout [Int: [Text.LayoutKey.AnchoredLayout]],
                       nextValue: () -> [Int: [Text.LayoutKey.AnchoredLayout]]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// Tells `ocPressedPlace` which block these texts belong to.
    @ViewBuilder func ocTexts(of block: Int, finding: Bool) -> some View {
        if finding {
            overlayPreferenceValue(Text.LayoutKey.self) { Color.clear.preference(key: OCShownTexts.self, value: [block: $0]) }
        } else {
            self
        }
    }

    /// Finds the letter of a message drawn with `finding` that is nearest to a point in this view.
    /// `scrolled` is how far its code and tables were scrolled sideways, which this copy of them isn't.
    func ocPressedPlace(at point: CGPoint, text: String, verbatim: Bool, scrolled: [Int: CGFloat] = [:],
                        found: @escaping (OCPressedPlace) -> Void) -> some View {
        overlayPreferenceValue(OCShownTexts.self) { shown in
            GeometryReader { area in
                Color.clear.onChange(of: OCPressedWords.place(at: point, in: shown, area: area, text: text, verbatim: verbatim,
                                                                    scrolled: scrolled),
                                     initial: true) { _, place in
                    if let place { found(place) }
                }
            }
        }
    }
}

extension Text.Layout {
    /// The lines of each paragraph. SwiftUI counts the letters of each paragraph from zero.
    var paragraphs: [[Line]] {
        var paragraphs: [[Line]] = []
        var last: CharacterIndex?
        for line in self {
            let letters = line.flatMap(\.characterIndices)
            if let last, let first = letters.min(), first > last {
                paragraphs[paragraphs.count - 1].append(line)
            } else {
                paragraphs.append([line])
            }
            last = letters.max()
        }
        return paragraphs
    }
}

@MainActor
enum OCPressedWords {
    private struct Shown {
        let part: IndexPath
        /// One very long message is drawn as several texts.
        var before = 0
        let origin: CGPoint
        let layout: Text.Layout
    }

    fileprivate static func place(at point: CGPoint, in shown: [Int: [Text.LayoutKey.AnchoredLayout]], area: GeometryProxy,
                                  text: String, verbatim: Bool, scrolled: [Int: CGFloat]) -> OCPressedPlace? {
        var texts: [Shown] = []
        if verbatim {
            texts = (shown[0] ?? []).enumerated().map { index, one in
                Shown(part: [0, 0], before: index * OCPlainMessageText.linesInPart, origin: area[one.origin], layout: one.layout)
            }
        } else {
            for piece in OCReplyLayout.of(text, taskLinks: []).pieces {
                guard let all = shown[piece.id] else { continue }
                func origin(_ one: Text.LayoutKey.AnchoredLayout) -> CGPoint {
                    let origin = area[one.origin]
                    return CGPoint(x: origin.x - (scrolled[piece.id] ?? 0), y: origin.y)
                }
                switch piece.block {
                case .table(let table):
                    guard all.count == table.header.count * (table.rows.count + 1) else { continue }
                    texts += all.enumerated().map { Shown(part: [piece.id, $0], origin: origin($1), layout: $1.layout) }
                case .code(let language, _) where language?.lowercased() == "mermaid":
                    // Drawn as a picture.
                    continue
                case .prose, .heading, .item, .quote, .code:
                    // A list mark and the name of a language come before the words.
                    if let last = all.last { texts.append(Shown(part: [piece.id, 0], origin: origin(last), layout: last.layout)) }
                case .rule, .drawing, .pictures:
                    continue
                }
            }
        }
        return nearest(to: point, in: texts)
    }

    private static func nearest(to point: CGPoint, in texts: [Shown]) -> OCPressedPlace? {
        let drawn = texts.compactMap { text -> (text: Shown, area: CGRect)? in
            let area = text.layout.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1.typographicBounds.rect) }
            return area.isNull ? nil : (text, area.offsetBy(dx: text.origin.x, dy: text.origin.y))
        }
        // The empty room beside a short line belongs to that line, so the height decides which block it is.
        // Only the cells of a table lie beside each other.
        let blocks = Dictionary(grouping: drawn) { [$0.text.part[0], $0.text.before] }.values.map { texts in
            let area = texts.reduce(CGRect.null) { $0.union($1.area) }
            return (texts: texts, top: area.minY, distance: max(0, area.minY - point.y, point.y - area.maxY))
        }
        let block = blocks.min { ($0.distance, $0.top) < ($1.distance, $1.top) }?.texts
        guard let text = block?.min(by: { gap(from: point, to: $0.area) < gap(from: point, to: $1.area) })?.text else { return nil }
        return letter(at: CGPoint(x: point.x - text.origin.x, y: point.y - text.origin.y), in: text)
    }

    private static func letter(at point: CGPoint, in text: Shown) -> OCPressedPlace? {
        let paragraphs = text.layout.paragraphs
        var closest: (distance: CGFloat, paragraph: Int, line: Text.Layout.Line)?
        for (index, lines) in paragraphs.enumerated() {
            for line in lines where line.contains(where: { $0[OCAddedWords.self] == nil }) {
                let area = line.typographicBounds.rect
                let distance = max(0, area.minY - point.y, point.y - area.maxY)
                if closest.map({ distance < $0.distance }) ?? true { closest = (distance, index, line) }
            }
        }
        guard let best = closest else { return nil }
        var nearest: (distance: CGFloat, index: Text.Layout.CharacterIndex)?
        for run in best.line where run[OCAddedWords.self] == nil {
            for letter in run {
                let area = letter.typographicBounds.rect
                let distance = max(0, area.minX - point.x, point.x - area.maxX)
                guard nearest.map({ distance < $0.distance }) ?? true, let index = letter.characterIndices.min() else { continue }
                nearest = (distance, index)
            }
        }
        guard let index = nearest?.index else { return nil }
        let runs = paragraphs[best.paragraph].joined()
        guard let start = runs.flatMap(\.characterIndices).min() else { return nil }
        let added = runs.filter { $0[OCAddedWords.self] != nil }.flatMap(\.characterIndices).count(where: { $0 < index })
        return OCPressedPlace(part: text.part, paragraph: text.before + best.paragraph, offset: start.distance(to: index) - added)
    }

    private static func gap(from point: CGPoint, to area: CGRect) -> CGFloat {
        hypot(max(0, area.minX - point.x, point.x - area.maxX), max(0, area.minY - point.y, point.y - area.maxY))
    }
}

#if os(iOS)
/// Notes where a touch begins and lets go of it at once, so scrolling, links and the message menu never wait for it.
struct OCTouchPlace: UIGestureRecognizerRepresentable {
    /// The point in this view, and its height in the window.
    let began: (CGPoint, CGFloat) -> Void

    final class Recognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var touched: ((CGFloat) -> Void)?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            if let touch = touches.first { touched?(touch.location(in: nil).y) }
            state = .failed
        }

        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = Recognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = recognizer
        connect(recognizer, context)
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) { connect(recognizer, context) }

    private func connect(_ recognizer: Recognizer, _ context: Context) {
        let converter = context.converter
        recognizer.touched = { began(converter.localLocation, $0) }
    }
}
#endif
