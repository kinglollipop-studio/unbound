import SwiftUI

struct OCActivityFacts {
    let title: String
    let icon: String
    let summary: String
    let fields: [(String, String)]
    let technical: [(String, String)]
    var page = "Activity"
}

extension OCToolCard {
    /// What a step was given and what came back, in the order it happened.
    var transcript: String {
        let result = output.compactMap { $0["text"].string }.joined(separator: "\n")
        let problem = error["message"].string ?? error.rendered
        let given = input["command"].string.map { "$ " + $0 } ?? (name == "execute" ? input["code"].string : nil) ?? (input == [:] ? "" : input.rendered)
        return [given, result, result.contains(problem) ? "" : problem]
            .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// One step of a turn. Its details open under it, never on another page.
struct OCStepRow: View {
    let tool: OCToolCard
    let open: Bool
    /// A later step worked. That doesn't mean this one was fixed.
    var recovered = false
    var marksContinuation = false
    var animated = false
    var tasks: [OCSession] = []
    var api: OCAPI? = nil
    let toggle: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size
    @State private var pictures: LookGallery?

    private struct LookGallery: Identifiable {
        let start: Int
        let items: [OCMediaItem]
        var id: String { items[start].id }
    }

    var body: some View {
        let failed = tool.activityFailed
        let alarming = failed && !recovered
        let continued = marksContinuation && recovered
        VStack(alignment: .leading, spacing: 2) {
            Button(action: toggle) {
                Group {
                    let row = stepLabel(failed: failed, alarming: alarming, continued: continued)
                    if continued {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                row.fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 0)
                                continuation.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                row
                                continuation.fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                    } else {
                        row
                    }
                }
                .font(.subheadline)
                .foregroundStyle(alarming ? palette.ink : palette.muted)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(continued ? "Work continued" : recovered ? "A later step worked" : "")
            .accessibilityHint(open ? "Hides the details" : "Shows the details")
            .accessibilityIdentifier("activity." + tool.id)
            if open {
                OCStepDetails(tool: tool)
                let qa = tool.artifactLookPictures.map(OCMediaItem.attachment)
                if let api, !qa.isEmpty {
                    OCPictureGroup(api: api, items: qa) { index, items in
                        pictures = LookGallery(start: index, items: items)
                    }
                    .accessibilityIdentifier("activity.artifact-look-pictures")
                    .sheet(item: $pictures) { gallery in
                        NavigationStack {
                            OCOpenedPictures(api: api, items: gallery.items, start: gallery.start,
                                             pane: .init { pictures = nil })
                        }
                    }
                }
            } else if let problem = tool.problem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .ocKeepsInView(open: open)
    }

    private var continuation: some View {
        Text("Work continued").font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
            .accessibilityHidden(true)
    }

    private func stepLabel(failed: Bool, alarming: Bool, continued: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: continued ? "arrow.turn.down.right" : failed ? "exclamationmark.circle" : tool.inProgress ? "clock" : "checkmark")
                .foregroundStyle(alarming ? palette.warn : palette.muted).font(.caption)
                .accessibilityHidden(true)
            Text(verbatim: tool.activityTitle(tasks: tasks)).multilineTextAlignment(.leading)
                .lineLimit(size.isAccessibilitySize ? nil : 2)
            if tool.inProgress { OCWorkingDots(animated: animated) }
            OCDisclosureChevron(open: open)
        }
    }
}

/// One action inside a script: what it did, and to which file or command.
struct OCInnerCallRow: View {
    let call: OCInnerCall
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: call.completed ? "checkmark" : call.running ? "clock" : call.failed ? "exclamationmark.circle" : "minus.circle")
                .foregroundStyle(call.failed ? palette.warn : palette.muted).font(.caption)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: call.title).font(.footnote.weight(.medium)).foregroundStyle(palette.ink)
                if let subject = call.subject {
                    Text(verbatim: subject).font(.footnote).foregroundStyle(palette.muted)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct OCDisclosureChevron: View {
    let open: Bool

    var body: some View {
        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
            .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
    }
}

struct OCStepDetails: View {
    private enum OutputFocus: Hashable { case topControl, preview }

    private struct OutputBounds: PreferenceKey {
        enum Part: Hashable { case text, preview }

        static var defaultValue: [Part: Anchor<CGRect>] { [:] }

        static func reduce(value: inout [Part: Anchor<CGRect>], nextValue: () -> [Part: Anchor<CGRect>]) {
            value.merge(nextValue(), uniquingKeysWith: { _, later in later })
        }
    }

    private struct OutputLayout: Equatable {
        let frame: CGRect
        let textTop: CGFloat?
        let previewHeight: CGFloat?
        let preview: String?
        let size: DynamicTypeSize
    }

    let tool: OCToolCard
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocOpenedParts) private var parts
    @Environment(\.dynamicTypeSize) private var size
    @State private var whole = false
    @State private var outputLayout: OutputLayout?
    @State private var returnAccessibilityFocus = false
    @State private var returnKeyboardFocus = false
    @AccessibilityFocusState private var accessibilityFocus: OutputFocus?
    @FocusState private var keyboardFocus: OutputFocus?

    /// Laying out a very long log at once would hold up scrolling.
    nonisolated private static let most = 20_000

    /// The first lines, or nil when the text is already short.
    nonisolated static func opening(_ text: String, lines: Int = 14, characters: Int = 1_200) -> String? {
        let sample = text.prefix(characters)
        let rows = sample.split(separator: "\n", maxSplits: lines, omittingEmptySubsequences: false)
        let head = rows.prefix(lines).joined(separator: "\n")
        return sample.endIndex != text.endIndex || head.count < sample.count ? head : nil
    }

    nonisolated static func display(_ text: String, whole: Bool) -> (text: String, action: String?, capped: Bool) {
        guard let opening = opening(text) else { return (text, nil, false) }
        let limit = text.prefix(most)
        let capped = limit.endIndex != text.endIndex
        let action = whole ? String(localized: "Show less")
            : capped ? String(localized: "Show more") : String(localized: "Show all")
        return (whole ? String(limit) : opening, action, capped)
    }

    var body: some View {
        let text = tool.transcript
        let opening = Self.opening(text)
        let display = Self.display(text, whole: whole)
        let calls = tool.innerCalls
        VStack(alignment: .leading, spacing: 8) {
            if !calls.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(calls.indices, id: \.self) { OCInnerCallRow(call: calls[$0]) }
                }
                .accessibilityIdentifier("activity.calls")
                Divider()
            }
            if text.isEmpty {
                Text(tool.inProgress ? "Nothing to show yet." : "This step didn’t return any text.")
                    .font(.footnote).foregroundStyle(palette.muted)
            } else {
                // Folding measures the preview alone, so nothing else may stay under it.
                output(display.text, preview: opening, capped: whole && display.capped)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { controls(text, preview: opening) }
                VStack(alignment: .leading, spacing: 0) { controls(text, preview: opening) }
            }
        }
        .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .ocKeepsInView(open: whole)
        .onChange(of: whole) { _, expanded in
            guard !expanded else { return }
            if returnAccessibilityFocus { accessibilityFocus = .preview }
            if returnKeyboardFocus { keyboardFocus = .preview }
            returnAccessibilityFocus = false
            returnKeyboardFocus = false
        }
    }

    private func output(_ text: String, preview: String?, capped: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if whole, preview != nil {
                button(Text("Show less")) { fold(from: .top, preview: preview) }
                    .accessibilityIdentifier("activity.output.top")
                    .accessibilityFocused($accessibilityFocus, equals: .topControl)
                    .focused($keyboardFocus, equals: .topControl)
            }
            VStack(alignment: .leading, spacing: 0) {
                outputText(text).textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("activity.details")
            .focusable(!whole && preview != nil)
            .focused($keyboardFocus, equals: .preview)
            .accessibilityFocused($accessibilityFocus, equals: .preview)
            .anchorPreference(key: OutputBounds.self, value: .bounds) { [.text: $0] }
            .overlay(alignment: .topLeading) {
                if whole, let preview {
                    // Measure at the real output width before changing the lazy row's height.
                    outputText(preview)
                        .hidden().accessibilityHidden(true).allowsHitTesting(false)
                        .anchorPreference(key: OutputBounds.self, value: .bounds) { [.preview: $0] }
                }
            }
            if capped {
                Text("Some output is hidden. Copy to read it all.").font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .backgroundPreferenceValue(OutputBounds.self) { bounds in
            if whole {
                GeometryReader { geometry in
                    let frame = geometry.frame(in: .named(OCOpenedPart.space))
                    let layout = OutputLayout(frame: frame, textTop: bounds[.text].map { frame.minY + geometry[$0].minY },
                                              previewHeight: bounds[.preview].map { geometry[$0].height }, preview: preview, size: size)
                    Color.clear.onChange(of: layout, initial: true) { _, measured in outputLayout = measured }
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private func outputText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.footnote.monospaced()).foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fold(from control: OCStepOutputFold.Control, preview: String?) {
        returnAccessibilityFocus = control == .top && accessibilityFocus == .topControl
        returnKeyboardFocus = control == .top && keyboardFocus == .topControl
        guard let foldOutput = parts?.foldOutput, let layout = outputLayout else { collapse(); return }
        let height = layout.preview == preview && layout.size == size ? layout.previewHeight : nil
        let fold = OCStepOutputFold(start: layout.frame.minY, textStart: layout.textTop,
                                    end: layout.frame.maxY, previewHeight: height)
        foldOutput(fold, control) { collapse() }
    }

    private func collapse() {
        outputLayout = nil
        whole = false
    }

    @ViewBuilder private func controls(_ text: String, preview: String?) -> some View {
        if let preview, let title = Self.display(text, whole: whole).action, let other = Self.display(text, whole: !whole).action {
            // The footer must keep its height when it changes labels, even near a layout breakpoint.
            button(Text(verbatim: title), reserving: Text(verbatim: other)) {
                if whole { fold(from: .bottom, preview: preview) }
                else {
                    parts?.willChange?()
                    whole = true
                }
            }
            .accessibilityIdentifier("activity.output.bottom")
        }
        if !text.isEmpty { button(Text("Copy")) { copyOCTranscriptText(text) } }
        Text(verbatim: tool.name).font(.caption).foregroundStyle(palette.muted)
            .lineLimit(1).truncationMode(.middle).frame(minHeight: 44)
            .accessibilityLabel("Tool: \(tool.name)")
    }

    private func button(_ title: Text, reserving alternate: Text? = nil,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if let alternate {
                ZStack(alignment: .leading) {
                    alternate.hidden().accessibilityHidden(true)
                    title
                }
            } else {
                title
            }
        }
        .buttonStyle(.plain).font(.footnote.weight(.medium)).foregroundStyle(palette.accentInk)
        .frame(minHeight: 44).contentShape(Rectangle())
    }
}

/// An update's facts, opened under its row.
struct OCActivityFactsView: View {
    let facts: OCActivityFacts
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !facts.summary.isEmpty {
                Text(verbatim: facts.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            OCActivityValues(entries: facts.fields)
            let raw = facts.technical.filter { !$0.1.isEmpty }
            if !raw.isEmpty {
                DisclosureGroup("Technical details") {
                    OCActivityValues(entries: raw, monospaced: true).padding(.top, 6)
                }
                .font(.footnote).tint(palette.muted).foregroundStyle(palette.muted)
            }
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity.details")
    }
}

struct OCActivityValues: View {
    let entries: [(String, String)]
    var monospaced = false

    var body: some View {
        let shown = entries.filter { !$0.1.isEmpty }
        ForEach(shown.indices, id: \.self) { index in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: shown[index].0).foregroundStyle(.secondary).font(.footnote)
                Text(verbatim: shown[index].1)
                    .font(monospaced ? .footnote.monospaced() : .callout)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
