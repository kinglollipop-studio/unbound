import SwiftUI
#if os(iOS)
import UIKit
typealias OCPlatformFont = UIFont
typealias OCPlatformColor = UIColor
#else
import AppKit
typealias OCPlatformFont = NSFont
typealias OCPlatformColor = NSColor
#endif

/// A message's words as one piece of text, right where the message is, so a selection can start in one paragraph
/// and end in another, or in a code block.
struct OCMessageSelection: View {
    let text: String
    let verbatim: Bool
    let ink: Color
    /// Where the message was pressed. Without a place, all of it is selected.
    let press: OCPress
    let done: () -> Void

    @State private var selection = OCSelectedText()
    @AppStorage("duet.code.fontSize") private var codeSize: Double = 12.5
    @AppStorage("duet.code.fontFamily") private var codeFamily = "SF Mono"
    @ScaledMetric(relativeTo: .body) private var scale = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            OCSelectableMessageText(
                text: OCMessageSelectionText.styled(
                    text, verbatim: verbatim, ink: OCPlatformColor(ink),
                    codeFont: Self.codeFont(codeFamily, size: min(max(codeSize, 9.5), 22) * scale)
                ),
                tint: OCPlatformColor(ink), selection: selection, press: press, done: done
            )
            HStack(spacing: 6) {
                Button {
                    copyOCTranscriptText(selection.text ?? text)
                    done()
                } label: { Text("Copy").modifier(OCSelectionTarget()) }
                .accessibilityIdentifier("message.selection.copy")
                Button(action: done) { Text("Done").modifier(OCSelectionTarget()) }
                    .accessibilityIdentifier("message.selection.done")
            }
            .buttonStyle(.plain).font(.subheadline.weight(.semibold))
        }
    }

    private static func codeFont(_ family: String, size: CGFloat) -> OCPlatformFont {
        CodeTypeface.resolve(family).postScriptName.flatMap { OCPlatformFont(name: $0, size: size) }
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

private struct OCSelectionTarget: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.frame(minWidth: 52, minHeight: 44, alignment: .leading).contentShape(Rectangle()).padding(.vertical, -4)
        #else
        content.frame(minWidth: 40, minHeight: 28, alignment: .leading).contentShape(Rectangle())
        #endif
    }
}

/// The part that is selected now, for the Copy button.
@MainActor
private final class OCSelectedText {
    var text: String?
}

extension NSAttributedString.Key {
    /// The block and cell the words come from, as in `OCPressedPlace`.
    static let ocPart = NSAttributedString.Key("unbound.part")
}

@MainActor
enum OCMessageSelectionText {
    /// The word at a place, or the one nearest to it.
    static func word(at place: OCPressedPlace, in text: NSAttributedString) -> NSRange? {
        var found: NSRange?
        text.enumerateAttribute(.ocPart, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            if value as? IndexPath == place.part { found = range; stop.pointee = true }
        }
        guard let part = found else { return nil }
        let string = text.string as NSString
        var line = string.paragraphRange(for: NSRange(location: part.location, length: 0))
        for _ in 0..<place.paragraph where NSMaxRange(line) < NSMaxRange(part) {
            line = string.paragraphRange(for: NSRange(location: NSMaxRange(line), length: 0))
        }
        line = NSIntersectionRange(line, part)
        guard line.length > 0 else { return nil }
        let letter = min(line.location + place.offset, NSMaxRange(line) - 1)
        var nearest: (distance: Int, word: NSRange)?
        string.enumerateSubstrings(in: line, options: [.byWords, .substringNotRequired]) { _, word, _, _ in
            let distance = max(0, word.location - letter, letter - NSMaxRange(word) + 1)
            if nearest.map({ distance < $0.distance }) ?? true { nearest = (distance, word) }
        }
        return nearest?.word ?? string.rangeOfComposedCharacterSequence(at: letter)
    }

    /// The same words as in the message, laid out the same way, without buttons between them.
    static func styled(_ text: String, verbatim: Bool, ink: OCPlatformColor,
                                   codeFont: OCPlatformFont) -> NSAttributedString {
        let body = OCPlatformFont.preferredFont(forTextStyle: .body)
        let base: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: ink, .paragraphStyle: paragraph()]
        if verbatim {
            return NSAttributedString(string: text, attributes: base.merging([.ocPart: IndexPath(indexes: [0, 0])]) { $1 })
        }
        let result = NSMutableAttributedString()
        let blocks = OCTranscriptBlock.parse(text)
        for (index, block) in blocks.enumerated() {
            let last = index == blocks.count - 1
            let piece: NSMutableAttributedString
            func mark(_ words: NSMutableAttributedString, cell: Int = 0) -> NSMutableAttributedString {
                words.addAttribute(.ocPart, value: IndexPath(indexes: [index, cell]), range: NSRange(location: 0, length: words.length))
                return words
            }
            switch block {
            case .prose(let prose):
                piece = mark(inline(prose, font: body, base: base, codeFont: codeFont))
            case .heading(let level, let heading):
                let font = bold(OCPlatformFont.preferredFont(forTextStyle: level == 1 ? .title3 : .headline))
                piece = mark(inline(heading, font: font, base: base, codeFont: codeFont))
            case .pictures(let pictures):
                piece = NSMutableAttributedString(string: pictures.map { $0.name.isEmpty ? $0.path : $0.name }.joined(separator: "\n"), attributes: base)
            case .drawing(let drawing):
                piece = NSMutableAttributedString(string: drawing.source, attributes: base)
                piece.addAttribute(.font, value: codeFont, range: NSRange(location: 0, length: piece.length))
            case .item(let marker, let depth, let text):
                piece = NSMutableAttributedString(string: String(repeating: "  ", count: depth) + marker + " ", attributes: base)
                piece.append(mark(inline(text, font: body, base: base, codeFont: codeFont)))
            case .quote(let text):
                piece = mark(inline(text, font: italic(body), base: base, codeFont: codeFont))
            case .table(let table):
                // Tabs between the cells, so a copied table lands in the cells of a spreadsheet.
                piece = NSMutableAttributedString()
                for (line, row) in ([table.header] + table.rows).enumerated() {
                    if line > 0 { piece.append(NSAttributedString(string: "\n", attributes: base)) }
                    for (column, cell) in row.enumerated() {
                        if column > 0 { piece.append(NSAttributedString(string: "\t", attributes: base)) }
                        piece.append(mark(inline(cell, font: line == 0 ? bold(body) : body, base: base, codeFont: codeFont),
                                          cell: line * table.header.count + column))
                    }
                }
            case .rule:
                piece = NSMutableAttributedString(string: "———", attributes: base)
            case .code(_, let source):
                piece = mark(NSMutableAttributedString(string: source, attributes: base))
                // No background of its own: it would cover the selection's highlight.
                piece.addAttribute(.font, value: codeFont, range: NSRange(location: 0, length: piece.length))
            }
            if !last {
                // The gap after a block belongs to its last line, so copying keeps single line breaks inside it.
                piece.append(NSAttributedString(string: "\n", attributes: base))
                let line = (piece.string as NSString).paragraphRange(for: NSRange(location: piece.length - 1, length: 0))
                var gap: CGFloat = 10
                if case .item = block, case .item = blocks[index + 1] { gap = 4 }
                piece.addAttribute(.paragraphStyle, value: paragraph(after: gap), range: line)
            }
            result.append(piece)
        }
        return result
    }

    private static func inline(_ text: String, font: OCPlatformFont, base: [NSAttributedString.Key: Any],
                               codeFont: OCPlatformFont) -> NSMutableAttributedString {
        let result = NSMutableAttributedString()
        let rich = OCTranscriptBlock.styled(text)
        for run in rich.runs {
            var attributes = base
            let intent = run.inlinePresentationIntent ?? []
            var face = intent.contains(.code) ? codeFont : font
            if intent.contains(.stronglyEmphasized) { face = bold(face) }
            if intent.contains(.emphasized) { face = italic(face) }
            attributes[.font] = face
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(rich[run.range].characters), attributes: attributes))
        }
        return result
    }

    private static func paragraph(after: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = after
        return style
    }

    #if os(iOS)
    private static func bold(_ font: UIFont) -> UIFont { adding(.traitBold, to: font) }
    private static func italic(_ font: UIFont) -> UIFont { adding(.traitItalic, to: font) }
    private static func adding(_ trait: UIFontDescriptor.SymbolicTraits, to font: UIFont) -> UIFont {
        font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
            .map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
    }
    #else
    private static func bold(_ font: NSFont) -> NSFont { NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
    private static func italic(_ font: NSFont) -> NSFont { NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
    #endif
}

#if os(iOS)
private struct OCSelectableMessageText: UIViewRepresentable {
    let text: NSAttributedString
    let tint: UIColor
    let selection: OCSelectedText
    let press: OCPress
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(selection: selection) }

    func makeUIView(context: Context) -> OCSelectionTextView {
        let view = OCSelectionTextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        // The conversation keeps scrolling; only the handles belong to this view.
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = "message.selection.text"
        view.delegate = context.coordinator
        view.press = press
        press.found = { [weak view] in
            // The conversation around the text still has to make room for it.
            Task { [weak view] in view?.stayUnderFinger() }
        }
        return view
    }

    func updateUIView(_ view: OCSelectionTextView, context: Context) {
        view.ended = done
        view.tintColor = tint
        view.linkTextAttributes = [.foregroundColor: tint, .underlineStyle: NSUnderlineStyle.single.rawValue]
        // Setting the same words again would interrupt a handle that is being dragged.
        if context.coordinator.shown != text {
            context.coordinator.shown = text
            // A reply that is still being written keeps what is already selected.
            let selected = view.selectedRange
            view.attributedText = text
            if NSMaxRange(selected) <= text.length { view.selectedRange = selected }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: OCSelectionTextView, context: Context) -> CGSize? {
        let width = min(proposal.width ?? .greatestFiniteMagnitude, 10_000)
        guard width > 0 else { return .zero }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: min(width, ceil(size.width)), height: ceil(size.height))
    }

    static func dismantleUIView(_ view: OCSelectionTextView, coordinator: Coordinator) {
        view.ended = nil
        view.press?.found = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var shown: NSAttributedString?
        private let selection: OCSelectedText

        init(selection: OCSelectedText) { self.selection = selection }

        func textViewDidChangeSelection(_ view: UITextView) {
            let range = view.selectedRange
            selection.text = range.length > 0 ? (view.text as NSString).substring(with: range) : nil
        }
    }
}

final class OCSelectionTextView: UITextView {
    var ended: (() -> Void)?
    var press: OCPress?
    private var started = false
    private var outside: UITapGestureRecognizer?
    private let outsideRule = OCTapOutside()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let outside { outside.view?.removeGestureRecognizer(outside) }
        outside = nil
        guard window != nil else { return }
        var parent = superview
        while let view = parent, !(view is UIScrollView) { parent = view.superview }
        if let parent {
            // A tap elsewhere in the conversation ends the selection. The system's Copy menu isn't inside it.
            let tap = UITapGestureRecognizer(target: self, action: #selector(tappedOutside))
            tap.cancelsTouchesInView = false
            outsideRule.text = self
            tap.delegate = outsideRule
            parent.addGestureRecognizer(tap)
            outside = tap
        }
        guard !started else { return }
        started = true
        let before = window.flatMap { Self.typing(in: $0) }
        Task { [weak self] in
            // The message menu is still closing, and it takes the selection with it.
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, let window else { return }
            // Somebody who already started to type elsewhere keeps the cursor.
            if let now = Self.typing(in: window) {
                if now.isDescendant(of: self) { return }
                if now !== before {
                    ended?()
                    return
                }
            }
            becomeFirstResponder()
            if let pressed {
                stayUnderFinger()
                selectedRange = pressed
            } else if press?.key != nil {
                // A touched message waits for the place under the finger instead of briefly selecting everything.
                let deadline = ContinuousClock.now + .seconds(1)
                while self.pressed == nil, ContinuousClock.now < deadline, self.window != nil {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard self.window != nil else { return }
                if let pressed = self.pressed {
                    stayUnderFinger()
                    selectedRange = pressed
                } else {
                    selectAll(nil)
                }
            } else {
                selectAll(nil)
            }
        }
    }

    private var pressed: NSRange? {
        press?.place.flatMap { OCMessageSelectionText.word(at: $0, in: attributedText) }
    }

    /// Code and tables take less room as plain text, so the words would end up above the finger.
    func stayUnderFinger() {
        guard window != nil, let press, let pressed,
              let start = position(from: beginningOfDocument, offset: pressed.location),
              let end = position(from: start, offset: pressed.length), let range = textRange(from: start, to: end) else { return }
        let word = convert(firstRect(for: range), to: nil)
        var parent = superview
        while let view = parent, !(view is UIScrollView) { parent = view.superview }
        guard let scroll = parent as? UIScrollView, word.midY.isFinite, abs(word.midY - press.height) > word.height else { return }
        let inset = scroll.adjustedContentInset, now = scroll.contentOffset.y
        let bottom = max(-inset.top, scroll.contentSize.height + inset.bottom - scroll.bounds.height)
        scroll.contentOffset.y = min(max(now + word.midY - press.height, -inset.top), max(bottom, now))
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, started { ended?() }
        return resigned
    }

    private static func typing(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let found = typing(in: child) { return found }
        }
        return nil
    }

    @objc private func tappedOutside() { ended?() }
}

/// Kept apart from the text view, which decides about its own selection gestures.
@MainActor
private final class OCTapOutside: NSObject, UIGestureRecognizerDelegate {
    weak var text: UIView?

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let text else { return false }
        // Leaves room for the handles and for the buttons right below the text.
        return !text.bounds.insetBy(dx: -24, dy: -48).contains(recognizer.location(in: text))
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#else
private struct OCSelectableMessageText: NSViewRepresentable {
    let text: NSAttributedString
    let tint: NSColor
    let selection: OCSelectedText
    let press: OCPress
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(selection: selection) }

    func makeNSView(context: Context) -> OCSelectionTextView {
        let view = OCSelectionTextView(frame: .zero)
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityIdentifier("message.selection.text")
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: OCSelectionTextView, context: Context) {
        view.ended = done
        view.linkTextAttributes = [.foregroundColor: tint, .underlineStyle: NSUnderlineStyle.single.rawValue]
        guard context.coordinator.shown != text, let storage = view.textStorage else { return }
        context.coordinator.shown = text
        let selected = view.selectedRange()
        storage.setAttributedString(text)
        if NSMaxRange(selected) <= text.length { view.setSelectedRange(selected) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OCSelectionTextView, context: Context) -> CGSize? {
        let width = min(proposal.width ?? .greatestFiniteMagnitude, 10_000)
        guard width > 0 else { return .zero }
        let size = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        return CGSize(width: min(width, ceil(size.width) + 1), height: ceil(size.height) + 1)
    }

    static func dismantleNSView(_ view: OCSelectionTextView, coordinator: Coordinator) { view.ended = nil }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var shown: NSAttributedString?
        private let selection: OCSelectedText

        init(selection: OCSelectedText) { self.selection = selection }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            selection.text = range.length > 0 ? (view.string as NSString).substring(with: range) : nil
        }
    }
}

final class OCSelectionTextView: NSTextView {
    var ended: (() -> Void)?
    private var started = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !started, window != nil else { return }
        started = true
        Task { [weak self] in
            await Task.yield()
            guard let self, let window else { return }
            window.makeFirstResponder(self)
            selectAll(nil)
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        // Tab goes on to Copy and Done, which act on this selection.
        let event = NSApp.currentEvent
        let tab = event?.type == .keyDown && event?.keyCode == 48
        if resigned, started, !tab { ended?() }
        return resigned
    }

    override func cancelOperation(_ sender: Any?) { ended?() }
}
#endif
