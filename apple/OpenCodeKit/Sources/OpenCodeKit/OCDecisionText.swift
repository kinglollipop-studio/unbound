import SwiftUI

extension EnvironmentValues {
    @Entry fileprivate var ocSelectingDecisionText: Bool? = nil
    @Entry var ocDecisionSelection: OCDecisionSelection?
    @Entry var ocDecisionCanSelectText = true
}

/// At most one text selection owns a card. Keep other answers inert until it closes.
@MainActor @Observable
final class OCDecisionSelection {
    private var owner: UUID?
    var isActive: Bool { owner != nil }

    func open(_ id: UUID) -> Bool {
        guard owner == nil || owner == id else { return false }
        owner = id
        return true
    }

    func close(_ id: UUID) {
        if owner == id { owner = nil }
    }
}

/// The same inline links as chat, with the system's range selection on all supported OS versions.
struct OCDecisionText: View {
    let text: String
    var verbatim = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocOpenedParts) private var parts
    @Environment(\.ocSelectingDecisionText) private var selecting
    @Environment(\.ocDecisionSelection) private var selection
    @Environment(\.ocDecisionCanSelectText) private var canSelectText
    @State private var selectingWords = false
    @State private var editor = UUID()
    @State private var press = OCPress()

    init(_ text: String, verbatim: Bool = false) {
        self.text = text
        self.verbatim = verbatim
    }

    var body: some View {
        let words = styled
        if selecting == false && !words.runs.contains(where: { $0.link != nil }) {
            Text(words).allowsHitTesting(false).accessibilityHidden(true)
        } else if selecting == false {
            Text(words).textSelection(.disabled).modifier(OCTranscriptLinks(words: words))
        } else { selectable(words) }
    }

    @ViewBuilder private func selectable(_ words: AttributedString) -> some View {
        let plain = String(words.characters)
        if selectingWords {
            OCMessageSelection(text: plain, verbatim: true, ink: palette.ink, press: press, done: closeWords)
                #if os(iOS)
                .background(alignment: .topLeading) {
                    // Keep the original wrapping long enough to locate the held word.
                    Text(words).ocTexts(of: 0, finding: true)
                        .frame(width: press.widths["decision"], alignment: .topLeading)
                        .fixedSize(horizontal: false, vertical: true)
                        .ocPressedPlace(at: press.point, text: plain, verbatim: true) { press.place = $0 }
                        .hidden().allowsHitTesting(false).accessibilityHidden(true)
                }
                #endif
                .onDisappear(perform: closeWords)
        } else {
            Text(words).modifier(OCTranscriptLinks(words: words))
                #if os(iOS)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { press.widths["decision"] = $0 }
                .gesture(OCTouchPlace { press.began("decision", at: $0, height: $1) })
                .onLongPressGesture(perform: selectWords)
                #else
                .contextMenu { Button("Select Text", action: selectWords) }
                #endif
                .accessibilityAction(named: Text("Select Text")) {
                    press.place = nil
                    selectWords()
                }
        }
    }

    private func selectWords() {
        // An option that already owns selection mode may use the inline selector inside it.
        guard canSelectText, selecting == true || selection?.open(editor) != false else { return }
        selectingWords = true
    }

    private func closeWords() {
        selectingWords = false
        selection?.close(editor)
    }

    private var styled: AttributedString {
        // The paired artifact reader is safe here. A task's file links, unlike artifacts,
        // could otherwise resolve against the unrelated parent chat's folder.
        var words = Self.words(text, verbatim: verbatim, artifacts: parts != nil)
        let links = words.runs.filter { $0.link != nil }.map(\.range)
        for range in links {
            words[range].swiftUI.foregroundColor = palette.accentInk
            words[range].swiftUI.underlineStyle = Text.LineStyle(pattern: .solid)
        }
        return words
    }

    private static func words(_ text: String, verbatim: Bool, artifacts: Bool) -> AttributedString {
        verbatim ? OCTranscriptLinks.literal(text, artifacts: artifacts) : OCTranscriptBlock.styled(text, artifacts: artifacts)
    }

    /// Link runs are already separate accessible controls; don't announce them again on the choice.
    static func choiceLabel(_ title: String, detail: String?, verbatimDetail: Bool = false, artifacts: Bool = false) -> String {
        func unlinked(_ words: AttributedString) -> String {
            words.runs.filter { $0.link == nil }.map { String(words[$0.range].characters) }
                .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let titleWords = words(title, verbatim: false, artifacts: artifacts)
        let plainTitle = unlinked(titleWords)
        let name = plainTitle.isEmpty ? String(titleWords.characters) : plainTitle
        guard let detail else { return name }
        let suffix = unlinked(words(detail, verbatim: verbatimDetail, artifacts: artifacts))
        return suffix.isEmpty ? name : "\(name), \(suffix)"
    }
}

/// Keep the option a button, but put the text's own gestures above it. Plain labels use
/// the same explicit Select Text entry as the message menu; a link never triggers the button.
struct OCDecisionTextAction: ViewModifier {
    let label: String
    var selected = false
    var fill: Color = .clear
    var cornerRadius: CGFloat = 0
    var identifier = ""
    var disclosure: Bool? = nil
    let action: (() -> Void)?
    @Environment(\.ocDecisionSelection) private var selection
    @Environment(\.ocDecisionCanSelectText) private var canSelectText
    @State private var selecting = false
    @State private var editor = UUID()

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content.environment(\.ocSelectingDecisionText, action == nil ? nil : selecting)
                .background {
                    if let action, !selecting {
                        Button {
                            guard !selecting, selection?.isActive != true else { return }
                            action()
                        } label: { shape.fill(fill).contentShape(shape) }
                        .buttonStyle(OCDecisionPress(shape: shape))
                        .disabled(selection?.isActive == true)
                        .accessibilityLabel(Text(verbatim: label))
                        .accessibilityIdentifier(identifier)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityValue(disclosure.map { $0 ? Text("Expanded") : Text("Collapsed") } ?? Text(verbatim: ""))
                        .accessibilityAction(named: Text("Select Text")) { selectText() }
                        .contextMenu { Button("Select Text", action: selectText) }
                    } else {
                        shape.fill(fill)
                    }
                }
            if selecting {
                OCCardButton("Done Selecting", .quiet, action: done)
            }
        }
        .onDisappear(perform: done)
    }

    private func selectText() {
        guard canSelectText, selection?.open(editor) != false else { return }
        selecting = true
    }

    private func done() {
        selecting = false
        selection?.close(editor)
    }
}

private struct OCDecisionPress: ButtonStyle {
    let shape: RoundedRectangle
    @Environment(\.duetPalette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                if configuration.isPressed { shape.fill(palette.ink.opacity(0.16)).allowsHitTesting(false) }
            }
    }
}
